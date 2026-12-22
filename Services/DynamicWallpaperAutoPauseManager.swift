import Foundation
import AppKit
import CoreGraphics
import Combine

/// 「屏幕休眠时 / 电池供电时」等触发型场景的播放策略（二档，参考 MirageWallpaper）。
/// - `keepRunning`：触发期间不主动干预播放器（继续播放）
/// - `pause`：触发期间暂停，条件解除后自动恢复
enum WallpaperPlaybackTriggerPolicy: String {
    case keepRunning
    case pause
}

/// 动态壁纸自动暂停管理器
/// 根据用户设置，在以下场景自动暂停/恢复动态壁纸：
/// 1. 前台存在其他应用时（排除 Finder，按屏幕独立判定）
/// 2. 检测到有全屏窗口覆盖桌面时（按屏幕独立暂停）
/// 3. 切换到电池供电时
@MainActor
final class DynamicWallpaperAutoPauseManager {
    static let shared = DynamicWallpaperAutoPauseManager()

    /// 由轮换调度器订阅：任一屏的自动暂停记账发生翻转（进入/离开）时发出，
    /// 调度器据此取消/重排下一次定时轮换，避免到点把刚被自动暂停的壁纸重新激活。
    static let autoPauseTrackingDidChangeNotification = Notification.Name(
        "com.waifux.autopause.trackingDidChange"
    )

    private var checkTimer: Timer?
    private var checkTimerCancellable: AnyCancellable?
    private var cancellables = Set<AnyCancellable>()
    /// 当前因前台存在其他应用而需要暂停的屏幕 ID 集合（按屏幕追踪）
    private var foregroundPausedScreenIDs: Set<String> = []
    /// 当前因「仅播放活动屏幕」应保持暂停的显示器。
    private var inactiveDisplayPausedScreenIDs: Set<String> = []
    /// 开启「仅播放活动屏幕」前已经手动暂停的显示器。策略解除时不应恢复这些屏幕。
    private var inactiveDisplayManuallyPausedScreenIDs: Set<String> = []
    /// 鼠标当前所在的显示器，用作活动屏幕。
    private var activeDisplayScreenID: String?
    /// 鼠标事件监听。全局监听覆盖 App 非前台时的移动，本地监听覆盖 App 前台时的移动。
    private var activeDisplayEventMonitors: [Any] = []
    /// 当前是否存在"电池供电"这一自动暂停原因。
    private var batteryPauseRequested = false
    /// 电池全局暂停期间被推迟的按屏恢复集合。
    /// 电池插入时若某屏已被其他自动原因暂停（不在全局快照里），电池期间该原因
    /// 解除时差量恢复会被 `hasActiveGlobalPauseReason` 挡住；若此时把差量记账
    /// 消费掉，插电后就再也没有恢复路径，壁纸会永久暂停。这里把"原因已解除"
    /// 的屏记下来，插电时统一恢复。
    private var deferredResumeScreenIDsAfterBattery: Set<String> = []
    /// 全局自动暂停（电池）前，原生视频壁纸里真实处于播放中的屏幕。
    private var globalAutoPausedNativePlayingScreenIDs: Set<String> = []
    /// 触发全局自动暂停（电池）前，原生视频里已经处于手动暂停状态的屏幕。
    private var globalAutoPausedNativeManuallyPausedScreenIDs: Set<String> = []
    /// 全局自动暂停（电池）对 Wallpaper Engine 的暂停所有权。
    private var externalBatteryPause = WallpaperBatteryPauseOwnership()
    /// 当前被全屏窗口覆盖的屏幕 ID 列表。
    private var fullscreenCoveredScreenIDs: Set<String> = []
    /// 全屏检测后台队列（避免 CGWindowListCopyWindowInfo 阻塞主线程）
    private let fullscreenDetectionQueue = DispatchQueue(label: "com.waifux.fullscreen-detection", qos: .utility)
    /// 因全屏覆盖而被自动暂停的原生视频屏幕。
    private var fullscreenAutoPausedScreenIDs: Set<String> = []
    /// 是否因全屏覆盖而自动暂停过 Wallpaper Engine。
    private var fullscreenAutoPausedExternalEngine = false
    private var pendingFullscreenCoveredScreenIDs: Set<String>?
    private var pendingFullscreenSampleCount = 0
    private let requiredStableFullscreenSamples = 2
    /// 因窗口覆盖比例触发而被自动暂停的屏幕 ID
    private var windowCoveragePausedScreenIDs: Set<String> = []
    /// 当前满足"窗口覆盖比例 ≥ 阈值"的屏幕 ID
    private var windowCoverageCoveredScreenIDs: Set<String> = []
    /// 前台应用窗口检测代次，丢弃前台切换后迟到的旧快照。
    private var foregroundDetectionGeneration: UInt64 = 0
    /// 关屏/休眠/解锁后的过渡宽限期截止时间。
    /// 此期间 CGWindowList 常短暂返回空列表，禁止据此把覆盖暂停误恢复。
    private var displayTransitionGraceUntil: Date?
    /// 过渡期结束后的延迟重检 work item（覆盖 AX 重绑 + 多轮 coverage 校准）
    private var pendingDisplayTransitionReevalWorkItem: DispatchWorkItem?
    /// 关屏/唤醒后尚未完成的强制重检次数；>0 时对“无外应用窗口”的低覆盖结果更保守。
    private var remainingPostDisplayTransitionPasses = 0
    private static let displayTransitionGraceDuration: TimeInterval = 1.0

    /// 前台应用变化观察者（用于替代 1s 轮询）
    private var appActivationObserver: Any?
    /// 前台应用切换防抖 Task，避免用户连击 Cmd-Tab 时连续触发暂停/恢复
    private var appSwitchDebounceTask: Task<Void, Never>?
    /// 主窗口收起到状态栏时会触发一次前台应用切换；这不是用户希望暂停壁纸的信号。
    private var suppressForegroundPauseUntil: Date?

    // AXObserver for window tracking (event-driven coverage detection)
    private var axObserver: AXObserver?
    private var axObserverRunLoopSource: CFRunLoopSource?
    private var currentAXElement: AXUIElement?
    /// 当前注册到 `axObserver` 的通知名，停用时按列表精确反注册。
    private var registeredAXNotifications: [String] = []
    /// Exit 等第三方关窗特效工具运行时，按屏记录首次观测到覆盖率低于恢复阈值的时间，
    /// 用于等特效层 `OverlayPanel` 播完后再恢复壁纸，避免关窗瞬间抢占与闪切。
    private var pendingWindowCoverageResumeSinceByScreenID: [String: Date] = [:]
    private var pendingWindowCoverageResumeWorkItem: DispatchWorkItem?
    private static let windowEffectOverlayHandoffGrace: TimeInterval = 0.35
    private static let windowEffectOverlayRecheckInterval: TimeInterval = 0.25
    private static let windowEffectOverlayMaxDeferDuration: TimeInterval = 6.5
    private lazy var windowCoverageCoalescer = LeadingTrailingCoalescer(
        gateInterval: 0.2,
        settleDelay: 0.5,
        queue: .main,
        onLeading: { [weak self] in
            Task { @MainActor [weak self] in
                self?.checkWindowCoverageAX()
            }
        },
        onTrailing: { [weak self] in
            Task { @MainActor [weak self] in
                self?.checkWindowCoverageAX()
            }
        }
    )
    private static let axCallbackLock = NSLock()
    private static var lastAXCallbackSignalTime: CFAbsoluteTime = 0
    private static let axCallbackSignalThrottle: CFTimeInterval = 0.05
    private static let windowCoverageHysteresisGap: CGFloat = 0.03

    private let pauseWhenOtherAppKey = "pause_when_other_app_foreground"
    private let pauseInactiveDisplaysKey = "pause_inactive_displays"
    private let pauseWhenFullscreenKey = "pause_when_fullscreen_covers"
    private let pauseOnBatteryKey = "pause_on_battery_power"
    private let batteryPolicyKey = "playback_policy_on_battery"
    private let displaySleepPolicyKey = "playback_policy_display_sleep"
    private let pauseWhenWindowCoverageKey = "pause_when_window_coverage"
    private let windowCoverageThresholdKey = "window_coverage_pause_threshold"

    /// 前台存在其他应用时自动暂停动态壁纸（排除 Finder）
    var pauseWhenOtherAppForeground: Bool {
        get { WaifuXPreferences.shared.bool(forKey: pauseWhenOtherAppKey) }
        set {
            WaifuXPreferences.shared.set(newValue, forKey: pauseWhenOtherAppKey)
            updateTimer()
        }
    }

    /// 仅让鼠标当前所在显示器继续播放动态壁纸，其他显示器暂停。
    var pauseInactiveDisplays: Bool {
        get { WaifuXPreferences.shared.bool(forKey: pauseInactiveDisplaysKey) }
        set {
            WaifuXPreferences.shared.set(newValue, forKey: pauseInactiveDisplaysKey)
            updateTimer()
        }
    }

    /// 检测到有全屏窗口覆盖时自动暂停动态壁纸
    var pauseWhenFullscreenCovers: Bool {
        get { WaifuXPreferences.shared.bool(forKey: pauseWhenFullscreenKey) }
        set {
            WaifuXPreferences.shared.set(newValue, forKey: pauseWhenFullscreenKey)
            updateTimer()
        }
    }

    /// 切换到电池供电时的播放策略（继续播放 / 暂停）。
    /// 首次读取时从旧布尔开关 `pause_on_battery_power` 迁移。
    var batteryPolicy: WallpaperPlaybackTriggerPolicy {
        get {
            if let raw = WaifuXPreferences.shared.string(forKey: batteryPolicyKey),
               let policy = WallpaperPlaybackTriggerPolicy(rawValue: raw) {
                return policy
            }
            let legacy = WaifuXPreferences.shared.object(forKey: pauseOnBatteryKey) as? Bool
            let policy: WallpaperPlaybackTriggerPolicy = (legacy == true) ? .pause : .keepRunning
            WaifuXPreferences.shared.set(policy.rawValue, forKey: batteryPolicyKey)
            return policy
        }
        set {
            WaifuXPreferences.shared.set(newValue.rawValue, forKey: batteryPolicyKey)
            // 同步旧布尔 key，保持其他读取方兼容
            WaifuXPreferences.shared.set(newValue == .pause, forKey: pauseOnBatteryKey)
            handleBatterySettingChange()
        }
    }

    /// 旧布尔开关兼容口：true 等价于 `batteryPolicy == .pause`。
    var pauseOnBatteryPower: Bool {
        get { batteryPolicy == .pause }
        set { batteryPolicy = newValue ? .pause : .keepRunning }
    }

    /// 显示器休眠时的播放策略（继续播放 / 暂停）。
    /// 默认 `.pause` 与历史行为一致：休眠期间暂停播放器省电，唤醒后自动恢复。
    var displaySleepPolicy: WallpaperPlaybackTriggerPolicy {
        get {
            if let raw = WaifuXPreferences.shared.string(forKey: displaySleepPolicyKey),
               let policy = WallpaperPlaybackTriggerPolicy(rawValue: raw) {
                return policy
            }
            return .pause
        }
        set {
            WaifuXPreferences.shared.set(newValue.rawValue, forKey: displaySleepPolicyKey)
        }
    }

    /// 非本应用窗口对某屏的累计覆盖比例 ≥ 阈值时，按屏暂停该屏壁纸
    var pauseWhenWindowCoverage: Bool {
        get { WaifuXPreferences.shared.bool(forKey: pauseWhenWindowCoverageKey) }
        set {
            WaifuXPreferences.shared.set(newValue, forKey: pauseWhenWindowCoverageKey)
            updateTimer()
        }
    }

    /// 覆盖比例阈值（百分比 30~100）。setter 兼容 0.30~1.0 与 30~100 两种入参。
    var windowCoveragePauseThreshold: Double {
        get {
            let raw = WaifuXPreferences.shared.double(forKey: windowCoverageThresholdKey)
            let percent = raw > 0 ? raw : 50
            return max(30, min(100, percent))
        }
        set {
            let percent = newValue > 1.0 ? newValue : newValue * 100
            let clamped = max(30, min(100, percent))
            WaifuXPreferences.shared.set(clamped, forKey: windowCoverageThresholdKey)
            guard BackgroundRuntimeRole.isHelper else { BackgroundRuntimeBridge.send("policy.reevaluate"); return }
            // 阈值变化时若开关已开，立即重算
            if pauseWhenWindowCoverage {
                if AXIsProcessTrusted() {
                    checkWindowCoverageAX()
                } else {
                    checkAndApply()
                }
            }
        }
    }

    private init() {
        guard BackgroundRuntimeRole.isHelper else { return }

        // 监听电源状态变化通知
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePowerSourceChange(_:)),
            name: .powerSourceDidChange,
            object: nil
        )
        // 监听前台应用变化（用于替代 1s 轮询检测前台应用）
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppActivationChange()
            }
        }

        // 监听 Space 切换（进出全屏会触发），避免全屏检测仅依赖 3s 轮询导致的恢复延迟
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleActiveSpaceChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        // 监听第三方关窗特效工具（如 Exit）启停，动态切换 AXObserver 销毁通知与恢复避让策略
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWorkspaceApplicationLifecycleChange(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWorkspaceApplicationLifecycleChange(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )

        // 关屏/休眠/唤醒：窗口列表与 AX 连接在过渡期不可靠，需宽限 + 重绑 + 重检。
        // 原生视频路径会在唤醒时全量 play 再 reevaluate；WE 路径原先没有统一唤醒钩子，
        // 这里由 AutoPause 统一兜底，避免覆盖暂停状态被空快照清掉后永久失效。
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleScreensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleScreensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        DistributedNotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        // 外接屏拔插：清掉已断屏的覆盖/非活动暂停记账，避免对幽灵 screenID 反复 pause
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func restoreSettings() {
        reevaluateCurrentState()
    }

    /// 当前是否处于沉浸模式：豁免所有窗口遮挡/前台/全屏/非活动屏自动暂停。
    private var isImmersionModeActive = false

    /// Scene 交接会 await 真实 GPU 首帧；期间 timer/AX/电源回调仍会进来。
    /// 此时 SIGSTOP 会把首帧生产者停住，再被误报为加载超时。设置出口会同步
    /// reevaluateCurrentState，暂停策略延后到交接结束施加，不丢用户偏好。
    private var canApplyAutomaticPlayback: Bool {
        !WallpaperEngineXBridge.shared.isSettingWallpaper && !isImmersionModeActive
    }

    /// 沉浸模式切换时的自动暂停豁免与恢复。
    func setImmersionModeActive(_ active: Bool) {
        guard isImmersionModeActive != active else { return }
        isImmersionModeActive = active

        if active {
            let inactiveToResume = inactiveDisplayPausedScreenIDs.subtracting(inactiveDisplayManuallyPausedScreenIDs)
            let screensToResume = foregroundPausedScreenIDs
                .union(fullscreenAutoPausedScreenIDs)
                .union(windowCoveragePausedScreenIDs)
                .union(inactiveToResume)

            foregroundPausedScreenIDs.removeAll()
            fullscreenCoveredScreenIDs.removeAll()
            fullscreenAutoPausedScreenIDs.removeAll()
            pendingFullscreenCoveredScreenIDs = nil
            pendingFullscreenSampleCount = 0
            windowCoverageCoveredScreenIDs.removeAll()
            windowCoveragePausedScreenIDs.removeAll()
            pendingWindowCoverageResumeSinceByScreenID.removeAll()
            pendingWindowCoverageResumeWorkItem?.cancel()
            pendingWindowCoverageResumeWorkItem = nil
            inactiveDisplayPausedScreenIDs.removeAll()
            inactiveDisplayManuallyPausedScreenIDs.removeAll()
            fullscreenAutoPausedExternalEngine = false

            if !screensToResume.isEmpty {
                notifyRotationSchedulerOfTrackingChange()
                if !batteryPauseRequested {
                    deferOrResumeScreens(screensToResume)
                }
            }
        } else {
            reevaluateCurrentState()
        }
    }

    /// 当动态壁纸刚被重新应用或被用户手动恢复时，立刻重新计算自动暂停状态。
    func reevaluateCurrentState() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("policy.reevaluate", [:]); return }
        guard canApplyAutomaticPlayback else { return }

        updateTimer()
        // Sleep can span the power-source notification and wake can arrive
        // before IOKit has published the new state. Re-read it here and
        // reapply a battery pause to any renderer just rebuilt after wake.
        if pauseOnBatteryPower {
            PowerSourceMonitor.shared.refreshState()
            if PowerSourceMonitor.shared.isOnBatteryPower {
                batteryPauseRequested = true
                applyGlobalPauseIfNeeded()
            } else if batteryPauseRequested {
                batteryPauseRequested = false
                resumeFromGlobalPauseIfPossible()
            }
        }
        // 唤醒/解锁路径常会先把播放器全部 play，再调 reevaluate。
        // 先按已追踪的暂停原因重新施加，避免空窗口快照把覆盖暂停清掉后壁纸继续播。
        reassertTrackedPauses()
    }

    // MARK: - 关屏 / 休眠 / 解锁过渡

    @objc private func handleScreensDidSleep() {
        DispatchQueue.main.async { [weak self] in
            self?.enterDisplayTransitionGrace()
        }
    }

    @objc private func handleScreensDidWake() {
        DispatchQueue.main.async { [weak self] in
            self?.handleDisplayBecameAvailable(reason: "screensWake")
        }
    }

    @objc private func handleSystemWillSleep() {
        DispatchQueue.main.async { [weak self] in
            self?.enterDisplayTransitionGrace()
        }
    }

    @objc private func handleSystemDidWake() {
        DispatchQueue.main.async { [weak self] in
            self?.handleDisplayBecameAvailable(reason: "systemWake")
        }
    }

    @objc private func handleScreenUnlocked() {
        // DistributedNotificationCenter 回调不保证主线程
        DispatchQueue.main.async { [weak self] in
            self?.handleDisplayBecameAvailable(reason: "screenUnlocked")
        }
    }

    @objc private func handleScreenParametersChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.pruneOrphanedPerScreenPauseState()
            self?.enterDisplayTransitionGrace()
            self?.schedulePostDisplayTransitionReevaluation()
        }
    }

    @objc private func handleWorkspaceApplicationLifecycleChange(_ notification: Notification) {
        // 任意应用启动或退出时立即使运行中应用身份缓存失效，保证下次自动暂停检测拿到最新 PID。
        cachedRunningApplicationIdentities = nil
        cachedRunningApplicationsUpdatedAt = 0
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              WallpaperAutoPauseApplicationIdentity.isWindowEffectOverlayApplication(app.bundleIdentifier) else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.isWindowEffectOverlayAppRunning() {
                self.cancelPendingWindowCoverageResume()
            }
            guard self.pauseWhenWindowCoverage else { return }
            self.updateTimer()
        }
    }

    /// 丢弃已不在 `NSScreen.screens` 上的按屏暂停记账（运行时窗口/进程由各壁纸服务自行回收）。
    private func pruneOrphanedPerScreenPauseState() {
        let currentIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let beforeCoverage = windowCoveragePausedScreenIDs.count
            + windowCoverageCoveredScreenIDs.count
        let beforeForeground = foregroundPausedScreenIDs.count
            + inactiveDisplayPausedScreenIDs.count
            + fullscreenAutoPausedScreenIDs.count

        windowCoveragePausedScreenIDs = windowCoveragePausedScreenIDs.intersection(currentIDs)
        windowCoverageCoveredScreenIDs = windowCoverageCoveredScreenIDs.intersection(currentIDs)
        let orphanedDeferredIDs = Set(pendingWindowCoverageResumeSinceByScreenID.keys).subtracting(currentIDs)
        if !orphanedDeferredIDs.isEmpty {
            cancelPendingWindowCoverageResume(for: orphanedDeferredIDs)
        }
        foregroundPausedScreenIDs = foregroundPausedScreenIDs.intersection(currentIDs)
        inactiveDisplayPausedScreenIDs = inactiveDisplayPausedScreenIDs.intersection(currentIDs)
        inactiveDisplayManuallyPausedScreenIDs = inactiveDisplayManuallyPausedScreenIDs.intersection(currentIDs)
        fullscreenAutoPausedScreenIDs = fullscreenAutoPausedScreenIDs.intersection(currentIDs)

        if let activeDisplayScreenID, !currentIDs.contains(activeDisplayScreenID) {
            self.activeDisplayScreenID = nil
        }

        let afterCoverage = windowCoveragePausedScreenIDs.count
            + windowCoverageCoveredScreenIDs.count
        let afterForeground = foregroundPausedScreenIDs.count
            + inactiveDisplayPausedScreenIDs.count
            + fullscreenAutoPausedScreenIDs.count
        if beforeCoverage != afterCoverage || beforeForeground != afterForeground {
            print("[AutoPause] pruned orphan per-screen pause state after display change (coverage \(beforeCoverage)→\(afterCoverage), other \(beforeForeground)→\(afterForeground))")
        }
    }

    private func enterDisplayTransitionGrace() {
        displayTransitionGraceUntil = Date().addingTimeInterval(Self.displayTransitionGraceDuration)
    }

    private var isInDisplayTransitionGrace: Bool {
        guard let displayTransitionGraceUntil else { return false }
        if Date() < displayTransitionGraceUntil {
            return true
        }
        self.displayTransitionGraceUntil = nil
        return false
    }

    /// 屏幕重新可用：进入宽限期、立刻按已有暂停原因重施压，并安排延迟重检。
    private func handleDisplayBecameAvailable(reason: String) {
        enterDisplayTransitionGrace()
        reassertTrackedPauses()
        schedulePostDisplayTransitionReevaluation()
        #if DEBUG
        print("[AutoPause] display available (\(reason)): grace=\(Self.displayTransitionGraceDuration)s trackedCoverage=\(windowCoveragePausedScreenIDs.count)")
        #endif
    }

    /// 宽限期结束后强制：重绑 AX + 重跑覆盖/前台/全屏检测（再补一轮，覆盖窗口晚恢复）。
    private func schedulePostDisplayTransitionReevaluation() {
        pendingDisplayTransitionReevalWorkItem?.cancel()
        // 两轮强制重检：第一轮结束后若窗口列表仍残缺，第二轮再校准。
        remainingPostDisplayTransitionPasses = 2

        let firstDelay = Self.displayTransitionGraceDuration + 0.15
        let first = DispatchWorkItem { [weak self] in
            self?.forceCoverageReevaluationAfterDisplayTransition()
        }
        pendingDisplayTransitionReevalWorkItem = first
        DispatchQueue.main.asyncAfter(deadline: .now() + firstDelay, execute: first)

        // 第二轮：外接屏/窗口服务有时会更晚才恢复完整 CGWindowList
        DispatchQueue.main.asyncAfter(deadline: .now() + firstDelay + 0.85) { [weak self] in
            self?.forceCoverageReevaluationAfterDisplayTransition()
        }
    }

    private func forceCoverageReevaluationAfterDisplayTransition() {
        let hasNative = VideoWallpaperManager.shared.isVideoWallpaperActive
        let hasExternal = WallpaperEngineXBridge.shared.isControllingExternalEngine
        guard hasNative || hasExternal else { return }
        guard !VideoWallpaperManager.shared.isScreenLocked else { return }

        // frontmost 通常不变，didActivate 不会触发；AX 连接在休眠后可能失效，必须主动重绑。
        if pauseWhenWindowCoverage {
            stopAXObserver()
            windowCoverageCoalescer.reset()
            if AXIsProcessTrusted() {
                if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                   isOtherAppInForeground() {
                    setupAXObserver(for: pid)
                }
                checkWindowCoverageAX()
            } else {
                checkWindowCoverage()
            }
        }

        if pauseWhenOtherAppForeground {
            reevaluateForegroundCoverage()
        }

        if pauseWhenFullscreenCovers {
            checkAndApply()
        }

        // 检测完成后，对仍被追踪的暂停原因再施加一次，盖住 VWM 唤醒 play 的竞态。
        // remainingPostDisplayTransitionPasses 由“可靠快照成功应用”路径递减，
        // 不能在这里提前减——否则异步 CGWindowList 回来时计数已是 0，会误 resume。
        reassertTrackedPauses()
    }

    /// 按当前追踪集合强制重新 pause（不改集合本身）。
    /// 用于唤醒/解锁后播放器被全量恢复、但自动暂停原因仍有效的场景。
    private func reassertTrackedPauses() {
        guard canApplyAutomaticPlayback else { return }
        guard !VideoWallpaperManager.shared.isScreenLocked else { return }
        guard !hasActiveGlobalPauseReason else { return }

        let ids = windowCoveragePausedScreenIDs
            .union(foregroundPausedScreenIDs)
            .union(inactiveDisplayPausedScreenIDs)
            .union(fullscreenAutoPausedScreenIDs)
        guard !ids.isEmpty else { return }

        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared

        for screenID in ids {
            if videoManager.isVideoWallpaperActive,
               let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                // 即使 rate 已是 0 也再 pause 一次无害；唤醒后常见 rate 已被 play 拉起。
                if !videoManager.isPaused(on: screen) {
                    videoManager.pauseWallpaper(for: screen, persistAsUserRequest: false)
                }
            }

            if weBridge.isControllingExternalEngine, weBridge.isManaging(screenID: screenID) {
                weBridge.pauseWallpaper(for: screenID, reason: "tracked-auto-pause")
            }
        }
    }

    func suppressForegroundPauseForMainWindowHide(duration: TimeInterval = 1.0) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("policy.suppressForegroundPauseForMainWindowHide", ["duration": duration]); return }

        suppressForegroundPauseUntil = Date().addingTimeInterval(duration)
    }

    /// 壁纸切换后清除前台暂停状态。
    /// 新启动的 wallpaper-wgpu 进程不应被旧的前台暂停状态误杀（SIGSTOP）。
    /// 当用户之后切走应用时，NSWorkspace app activation 通知会重新施加前台暂停。
    func clearForegroundPauseForWallpaperSwitch() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("policy.clearForegroundPauseForWallpaperSwitch", [:]); return }

        foregroundDetectionGeneration &+= 1
        // The video manager resets its renderer pause state while replacing a
        // video. Allow a battery-triggered global pause to snapshot the new
        // player again; otherwise the old non-empty bookkeeping makes
        // applyGlobalPauseIfNeeded() return early and the new renderer plays
        // on battery until the next power-source transition.
        globalAutoPausedNativePlayingScreenIDs.removeAll()
        globalAutoPausedNativeManuallyPausedScreenIDs.removeAll()

        let pausedIDs = foregroundPausedScreenIDs.union(inactiveDisplayPausedScreenIDs)
        foregroundPausedScreenIDs.removeAll()
        inactiveDisplayPausedScreenIDs.removeAll()
        inactiveDisplayManuallyPausedScreenIDs.removeAll()
        activeDisplayScreenID = nil

        // 同理：壁纸切换后旧的 coverage 状态对新进程无意义，清掉等下一轮 checkAndApply 重建
        windowCoveragePausedScreenIDs.removeAll()
        windowCoverageCoveredScreenIDs.removeAll()
        cancelPendingWindowCoverageResume()
        notifyRotationSchedulerOfTrackingChange()

        guard !pausedIDs.isEmpty else { return }

        let weBridge = WallpaperEngineXBridge.shared
        if weBridge.isControllingExternalEngine {
            for screenID in pausedIDs where weBridge.isManaging(screenID: screenID) {
                weBridge.resumeWallpaper(for: screenID)
            }
            // FIX: 确保全局恢复。per-screen resume 可能无法清除 isExternalPaused 全局标志，
            // 导致新壁纸仍被视为处于暂停状态。
            if weBridge.isExternalPaused {
                weBridge.resumeWallpaper()
            }
        }

        let videoManager = VideoWallpaperManager.shared
        // 用户点过「暂停动态壁纸」后换片必须继续停。这里只清前台/覆盖自动暂停，
        // 不能把状态栏手动暂停冲掉。
        if videoManager.isVideoWallpaperActive, !videoManager.isPaused {
            for screen in NSScreen.screens where pausedIDs.contains(screen.wallpaperScreenIdentifier) {
                if !fullscreenAutoPausedScreenIDs.contains(screen.wallpaperScreenIdentifier) {
                    videoManager.resumeWallpaper(for: screen, persistAsUserRequest: false)
                }
            }
        }

        // 电池全局暂停期间换片：上面清掉了旧快照，必须立即重新快照并把新播放器
        // 压回暂停，否则新壁纸会在电池供电下直接播放，直到下一次电源切换。
        if hasActiveGlobalPauseReason {
            applyGlobalPauseIfNeeded()
        }
    }

    private func updateTimer() {
        guard BackgroundRuntimeRole.isHelper else { BackgroundRuntimeBridge.send("policy.reevaluate"); return }

        let needsPollingForFullscreenOrForeground = pauseWhenFullscreenCovers
            || pauseWhenOtherAppForeground
            || pauseInactiveDisplays
        // AX 事件在长期空闲后可能停更。遮挡暂停必须保留慢轮询，否则窗口关掉后永远不恢复。
        let needsPollingForWindowCoverage = pauseWhenWindowCoverage
        let hasDynamicWallpaper = VideoWallpaperManager.shared.isVideoWallpaperActive
            || WallpaperEngineXBridge.shared.isControllingExternalEngine
        let needsTimer = hasDynamicWallpaper
            && (needsPollingForFullscreenOrForeground || needsPollingForWindowCoverage)
        if needsTimer {
            // 共用一个轮询，覆盖无法仅靠通知捕获的状态变化：
            // - 全屏覆盖：CGWindowList 无法用通知替代
            // - 前台覆盖：app 已经是 frontmost 时（如最小化所有窗口后再从 dock
            //   还原），NSWorkspace.didActivateApplicationNotification 不会触发，
            //   仅靠通知会漏掉 "frontmost app 的窗口可见性变化" 这条事件流，
            //   必须用 timer 兜底重检 CGWindowList。
            // - 窗口覆盖比例：同样依赖 CGWindowList 周期性扫描；当 Exit 等第三方关窗特效工具
            //   运行时摘除了 AXUIElementDestroyed，改为 1s 轻轮询保证关窗后及时恢复。
            let pollingInterval: TimeInterval = (pauseWhenWindowCoverage && isWindowEffectOverlayAppRunning()) ? 1.0 : 3.0
            startTimer(interval: pollingInterval)
        } else {
            stopTimer()
        }
        if !pauseWhenOtherAppForeground {
            foregroundDetectionGeneration &+= 1
        }
        syncForegroundPauseRequest()
        syncInactiveDisplayPauseRequest()
        syncBatteryPauseRequest()

        if !pauseWhenFullscreenCovers {
            pendingFullscreenCoveredScreenIDs = nil
            pendingFullscreenSampleCount = 0
            fullscreenCoveredScreenIDs.removeAll()

            if !fullscreenAutoPausedScreenIDs.isEmpty {
                let screenIDs = fullscreenAutoPausedScreenIDs
                fullscreenAutoPausedScreenIDs.removeAll()
                let stillPausedByOther = foregroundPausedScreenIDs
                    .union(inactiveDisplayPausedScreenIDs)
                    .union(windowCoveragePausedScreenIDs)
                deferOrResumeScreens(screenIDs, blockedByOtherReasons: stillPausedByOther)
            }

            // 旧版全局 WE 全屏暂停标志：关闭开关时兜底恢复
            if fullscreenAutoPausedExternalEngine {
                fullscreenAutoPausedExternalEngine = false
                if !hasActiveGlobalPauseReason,
                   WallpaperEngineXBridge.shared.isControllingExternalEngine,
                   WallpaperEngineXBridge.shared.isExternalPaused {
                    WallpaperEngineXBridge.shared.resumeWallpaper()
                }
            }
        }

        if !pauseWhenWindowCoverage {
            windowCoverageCoveredScreenIDs.removeAll()
            cancelPendingWindowCoverageResume()

            if !windowCoveragePausedScreenIDs.isEmpty {
                let screenIDs = windowCoveragePausedScreenIDs
                windowCoveragePausedScreenIDs.removeAll()
                let stillPausedByOther = foregroundPausedScreenIDs
                    .union(inactiveDisplayPausedScreenIDs)
                    .union(fullscreenAutoPausedScreenIDs)
                deferOrResumeScreens(screenIDs, blockedByOtherReasons: stillPausedByOther)
                let weBridge = WallpaperEngineXBridge.shared
                if !hasActiveGlobalPauseReason, weBridge.isControllingExternalEngine {
                    for sid in screenIDs.subtracting(stillPausedByOther)
                        where weBridge.isManaging(screenID: sid) {
                        weBridge.resumeWallpaper(for: sid)
                    }
                }
            }
        }

        // 窗口覆盖 + AX 可用：事件驱动模式，立即 setup AXObserver
        if hasDynamicWallpaper && pauseWhenWindowCoverage && AXIsProcessTrusted() {
            handleAppActivationChange()
            checkWindowCoverageAX()
        }

        // 窗口覆盖关闭时，停止 AXObserver
        if !hasDynamicWallpaper || !pauseWhenWindowCoverage {
            stopAXObserver()
            windowCoverageCoalescer.reset()
        }
    }

    private func startTimer(interval: TimeInterval) {
        stopTimer()
        // 使用 Combine Timer.publish 替代 Timer.scheduledTimer（后者闭包非 @MainActor，
        // 用 Task { @MainActor } 包装会触发 _dispatch_assert_queue_fail）
        checkTimerCancellable = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { @MainActor [weak self] _ in
                self?.checkAndApply()
            }
        checkAndApply()
    }

    private func stopTimer() {
        checkTimerCancellable?.cancel()
        checkTimerCancellable = nil
        checkTimer?.invalidate()
        checkTimer = nil
        stopAXObserver()
        cancelPendingWindowCoverageResume()
    }

    private func checkAndApply() {
        guard canApplyAutomaticPlayback else { return }
        let hasNative = VideoWallpaperManager.shared.isVideoWallpaperActive
        let hasExternal = WallpaperEngineXBridge.shared.isControllingExternalEngine
        guard hasNative || hasExternal else {
            // Policy flags may stay enabled after switching to a static wallpaper.
            // There is nothing to inspect until a dynamic wallpaper is applied again.
            stopTimer()
            foregroundDetectionGeneration &+= 1
            foregroundPausedScreenIDs.removeAll()
            inactiveDisplayPausedScreenIDs.removeAll()
            inactiveDisplayManuallyPausedScreenIDs.removeAll()
            activeDisplayScreenID = nil
            // A renderer can be absent briefly while wake recovery replaces it.
            // Keep the current battery fact so the replacement is paused too.
            batteryPauseRequested = pauseOnBatteryPower
                && PowerSourceMonitor.shared.isOnBatteryPower
            deferredResumeScreenIDsAfterBattery.removeAll()
            globalAutoPausedNativePlayingScreenIDs.removeAll()
            globalAutoPausedNativeManuallyPausedScreenIDs.removeAll()
            externalBatteryPause.reset()
            fullscreenCoveredScreenIDs.removeAll()
            fullscreenAutoPausedScreenIDs.removeAll()
            fullscreenAutoPausedExternalEngine = false
            pendingFullscreenCoveredScreenIDs = nil
            pendingFullscreenSampleCount = 0
            windowCoveragePausedScreenIDs.removeAll()
            windowCoverageCoveredScreenIDs.removeAll()
            cancelPendingWindowCoverageResume()
            return
        }

        // 锁屏/解锁期间由 VideoWallpaperManager 自行管理播放状态，AutoPause 不介入，避免竞态
        guard !VideoWallpaperManager.shared.isScreenLocked else { return }

        // 前台覆盖检测兜底：当 frontmost app 没切换、但其窗口可见性变了
        // （例如所有窗口最小化后从 dock 重新还原），didActivate 不会触发，
        // 这里用 timer 周期同步重检。
        if pauseWhenOtherAppForeground {
            reevaluateForegroundCoverage()
        }

        if pauseInactiveDisplays {
            reevaluateInactiveDisplayPause()
        }

        // 窗口覆盖比例检测（按屏）。AX 事件为主，timer 兜底：观察者挂掉或
        // 覆盖窗口无 AX 通知时，长期暂停后仍能恢复。
        if pauseWhenWindowCoverage {
            checkWindowCoverage()
        }

        // Timer 驱动的全屏覆盖检测
        guard pauseWhenFullscreenCovers else { return }

        // 主线程先快照各屏 frame/ID，再把重量级 CGWindowList 放到后台。
        // NSScreen 必须在主线程读；后台读 NSScreen.screens 在多显示器下常会漏掉外接屏。
        let screenFrames = currentScreenFrames()
        guard !screenFrames.isEmpty else { return }
        let excludedProcessIDs = autoPauseExcludedProcessIDs()

        fullscreenDetectionQueue.async { [weak self, screenFrames, excludedProcessIDs] in
            guard let self else { return }
            let newFullscreenIDs = Self.fullscreenCoveredScreenIDs(in: screenFrames, excluding: excludedProcessIDs)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.isWindowSnapshotCurrent(excluding: excludedProcessIDs) else { return }
                self.applyFullscreenDetectionResult(newFullscreenIDs: newFullscreenIDs)
            }
        }
    }

    /// 在主线程处理全屏检测结果（原生视频 + WE 均按屏 pause/resume）
    private func applyFullscreenDetectionResult(newFullscreenIDs: Set<String>) {
        guard canApplyAutomaticPlayback, pauseWhenFullscreenCovers else { return }
        // 关屏/唤醒过渡期窗口列表常为空：若从“有全屏”跳到“无全屏”，丢弃本次结果，
        // 等宽限期后的强制重检再决定是否真正离开全屏。
        if isInDisplayTransitionGrace,
           newFullscreenIDs.isEmpty,
           !fullscreenCoveredScreenIDs.isEmpty {
            pendingFullscreenCoveredScreenIDs = nil
            pendingFullscreenSampleCount = 0
            return
        }

        guard newFullscreenIDs != fullscreenCoveredScreenIDs else {
            pendingFullscreenCoveredScreenIDs = nil
            pendingFullscreenSampleCount = 0
            return
        }
        guard isStableFullscreenTransition(to: newFullscreenIDs) else { return }

        let previouslyCoveredIDs = fullscreenCoveredScreenIDs
        fullscreenCoveredScreenIDs = newFullscreenIDs

        // 恢复：离开全屏覆盖的屏幕
        let screenIDsToResume = fullscreenAutoPausedScreenIDs.subtracting(newFullscreenIDs)
        if !screenIDsToResume.isEmpty {
            fullscreenAutoPausedScreenIDs.subtract(screenIDsToResume)
            notifyRotationSchedulerOfTrackingChange()
            // 排除当前被前台暂停或窗口覆盖比例暂停的屏幕（独立机制，不应被全屏恢复 override）
            let filteredResumeIDs = screenIDsToResume
                .subtracting(foregroundPausedScreenIDs)
                .subtracting(inactiveDisplayPausedScreenIDs)
                .subtracting(windowCoveragePausedScreenIDs)
            if !filteredResumeIDs.isEmpty, !isInDisplayTransitionGrace {
                deferOrResumeScreens(filteredResumeIDs)
            }
        }

        // 暂停：新进入全屏覆盖的屏幕（原生视频 + WE 都按屏）
        let screenIDsToPause = newFullscreenIDs.subtracting(previouslyCoveredIDs)
        if !screenIDsToPause.isEmpty {
            let pausedIDs = pauseScreens(byIDs: screenIDsToPause)
            fullscreenAutoPausedScreenIDs.formUnion(pausedIDs)
            notifyRotationSchedulerOfTrackingChange()
        }

        // 兼容旧路径：若此前走了全局 WE pause，而当前已无 WE 管理屏处于全屏覆盖，则清掉全局标志。
        // 新逻辑不再主动调用全局 pauseWallpaper()。
        if fullscreenAutoPausedExternalEngine {
            let weBridge = WallpaperEngineXBridge.shared
            let stillCoveringWE = newFullscreenIDs.contains { weBridge.isManaging(screenID: $0) }
            if !stillCoveringWE {
                if !hasActiveGlobalPauseReason, weBridge.isExternalPaused {
                    // 仅在全局暂停完全由旧逻辑引起、且没有其它 per-screen 暂停时才 resume 全局
                    let anyPerScreenWEPaused = fullscreenAutoPausedScreenIDs.contains { weBridge.isManaging(screenID: $0) }
                        || foregroundPausedScreenIDs.contains { weBridge.isManaging(screenID: $0) }
                        || windowCoveragePausedScreenIDs.contains { weBridge.isManaging(screenID: $0) }
                    if !anyPerScreenWEPaused {
                        weBridge.resumeWallpaper()
                    }
                }
                fullscreenAutoPausedExternalEngine = false
            }
        }
    }

    // MARK: - 电池供电处理

    private func handleBatterySettingChange() {
        guard BackgroundRuntimeRole.isHelper else { BackgroundRuntimeBridge.send("policy.reevaluate"); return }

        if pauseOnBatteryPower {
            PowerSourceMonitor.shared.startMonitoring()
        } else {
            PowerSourceMonitor.shared.stopMonitoring()
        }
        syncBatteryPauseRequest()
    }

    @objc private func handlePowerSourceChange(_ notification: Notification) {
        guard pauseOnBatteryPower else { return }
        guard let userInfo = notification.userInfo,
              let isOnBattery = userInfo["isOnBatteryPower"] as? Bool else { return }

        if isOnBattery {
            handleBatterySwitchedToBattery()
        } else {
            handleBatterySwitchedToAC()
        }
    }

    /// 切换到电池供电：自动暂停壁纸（如果正在播放）
    private func handleBatterySwitchedToBattery() {
        batteryPauseRequested = true
        // 扩展自己读电源状态；这里 force 通知只用于立即唤醒它重算，避免等 30s 轮询。
        syncPauseOnBatteryToExtension(forceNotify: true)
        applyGlobalPauseIfNeeded()
    }

    /// 切换回 AC 电源：如果之前是电池自动暂停的，恢复播放
    private func handleBatterySwitchedToAC() {
        batteryPauseRequested = false
        syncPauseOnBatteryToExtension(forceNotify: true)
        resumeFromGlobalPauseIfPossible()
    }

    /// 把「使用电池时暂停」开关镜像给系统壁纸扩展。
    ///
    /// 只同步开关值：扩展的 PowerMonitor 自己检测电池/低功耗状态并决定何时暂停，
    /// 因此不依赖本类在电源切换瞬间是否在线，插电后也能自愈。
    /// `forceNotify` 仅用于电源切换时唤醒扩展立即重算。
    private func syncPauseOnBatteryToExtension(forceNotify: Bool = false) {
        guard BackgroundRuntimeRole.isHelper else { return }
        LockScreenWallpaperService.shared.setPauseOnBattery(pauseOnBatteryPower, forceNotify: forceNotify)
    }

    // MARK: - 前台应用检测（按屏幕）

    /// 前台应用切换时由通知驱动，无需轮询
    private func handleAppActivationChange() {
        guard canApplyAutomaticPlayback else { return }
        guard pauseWhenOtherAppForeground || pauseInactiveDisplays || pauseWhenWindowCoverage else { return }
        guard !isForegroundPauseSuppressed else { return }
        let hasNative = VideoWallpaperManager.shared.isVideoWallpaperActive
        let hasExternal = WallpaperEngineXBridge.shared.isControllingExternalEngine
        guard hasNative || hasExternal else { return }
        guard !VideoWallpaperManager.shared.isScreenLocked else { return }

        appSwitchDebounceTask?.cancel()
        appSwitchDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return // 被取消
            }
            guard let self else { return }

            // 前台覆盖检测（保持原逻辑）
            if self.pauseWhenOtherAppForeground {
                self.reevaluateForegroundCoverage()
            }

            if self.pauseInactiveDisplays {
                self.reevaluateInactiveDisplayPause()
            }

            // AXObserver 管理（窗口覆盖事件驱动）
            if self.pauseWhenWindowCoverage {
                let frontApp = NSWorkspace.shared.frontmostApplication
                let bundleID = frontApp?.bundleIdentifier
                let axTrusted = AXIsProcessTrusted()

                if let pid = frontApp?.processIdentifier,
                   WallpaperAutoPauseApplicationIdentity.shouldInspectForeground(bundleID) {
                    if axTrusted {
                        // 非 Finder 且非本应用：启动 AXObserver + 立即检测一次
                        self.setupAXObserver(for: pid)
                        self.checkWindowCoverageAX()
                    } else {
                        // 无 AX 路径使用 exact union + hysteresis 回退机制
                        self.checkWindowCoverage()
                    }
                } else if axTrusted {
                    // Finder 或本应用前台：停止 AXObserver，由最新快照决定是否恢复。
                    // 覆盖检测仍会统计所有非本应用窗口，不依赖 frontmost。
                    self.stopAXObserver()
                    self.checkWindowCoverageAX()
                } else {
                    // 无 AX 路径：Finder/本应用前台时也应按窗口列表重算，不能直接清覆盖暂停。
                    // 解锁瞬间 frontmost 常短暂落到 Finder/本应用，旧逻辑会误 resume。
                    self.stopAXObserver()
                    if self.isInDisplayTransitionGrace {
                        self.reassertTrackedPauses()
                    } else {
                        self.checkWindowCoverage()
                    }
                }
            }
        }
    }

    /// 共享的前台覆盖重新评估逻辑：通知路径（防抖后）与 timer 兜底路径都调它，
    /// 计算当前 frontmost app 的可见窗口覆盖了哪些屏幕，与上一次状态做差量
    /// pause/resume。
    private func reevaluateForegroundCoverage() {
        guard pauseWhenOtherAppForeground else { return }
        guard !isForegroundPauseSuppressed else { return }
        foregroundDetectionGeneration &+= 1
        let generation = foregroundDetectionGeneration

        let hasNative = VideoWallpaperManager.shared.isVideoWallpaperActive
        let hasExternal = WallpaperEngineXBridge.shared.isControllingExternalEngine
        guard hasNative || hasExternal else { return }
        guard !VideoWallpaperManager.shared.isScreenLocked else { return }

        guard let frontmostApp = NSWorkspace.shared.frontmostApplication else {
            applyForegroundCoverageResult(newForegroundPausedIDs: [])
            return
        }

        let frontmostBundleID = frontmostApp.bundleIdentifier

        // The app/Finder path cannot cover the desktop for this policy. Keep
        // the fast path synchronous, but do not enumerate the window server.
        guard WallpaperAutoPauseApplicationIdentity.shouldInspectForeground(frontmostBundleID) else {
            applyForegroundCoverageResult(newForegroundPausedIDs: [])
            return
        }

        let frontmostPID = frontmostApp.processIdentifier
        let excludedProcessIDs = autoPauseExcludedProcessIDs()
        guard !excludedProcessIDs.contains(frontmostPID) else {
            applyForegroundCoverageResult(newForegroundPausedIDs: [])
            return
        }
        let screenFrames = currentScreenFrames()
        guard !screenFrames.isEmpty else {
            applyForegroundCoverageResult(newForegroundPausedIDs: [])
            return
        }

        // CGWindowListCopyWindowInfo can block while Spaces/display state is
        // changing. Only the small AppKit snapshot stays on the main actor.
        fullscreenDetectionQueue.async { [weak self, screenFrames, frontmostPID, generation, excludedProcessIDs] in
            let newForegroundPausedIDs = Self.foregroundAppCoveredScreenIDs(
                frontmostPID: frontmostPID,
                screenFrames: screenFrames
            )

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.foregroundDetectionGeneration == generation,
                      self.isWindowSnapshotCurrent(excluding: excludedProcessIDs) else {
                    return
                }
                self.applyForegroundCoverageResult(
                    newForegroundPausedIDs: newForegroundPausedIDs
                )
            }
        }
    }

    /// Apply a foreground-window snapshot on the main actor.
    private func applyForegroundCoverageResult(newForegroundPausedIDs: Set<String>) {
        guard canApplyAutomaticPlayback, pauseWhenOtherAppForeground else { return }
        let previouslyPausedIDs = foregroundPausedScreenIDs

        // 关屏/唤醒过渡期：窗口列表常短暂为空。若此前已有前台暂停，
        // 不能把空结果当成“前台已离开”而 resume。
        if isInDisplayTransitionGrace,
           newForegroundPausedIDs.isEmpty,
           !previouslyPausedIDs.isEmpty {
            reassertTrackedPauses()
            return
        }

        guard newForegroundPausedIDs != previouslyPausedIDs else {
            // 集合未变，但唤醒后播放器可能已被全量 play，强制再施压
            if !newForegroundPausedIDs.isEmpty {
                applyPerScreenForegroundPause(screenIDs: newForegroundPausedIDs)
            }
            return
        }
        foregroundPausedScreenIDs = newForegroundPausedIDs
        notifyRotationSchedulerOfTrackingChange()

        // 仍被独立机制（全屏/非活动屏/窗口覆盖）压住的屏不能被前台恢复 override
        let stillBlocked = fullscreenAutoPausedScreenIDs
            .union(inactiveDisplayPausedScreenIDs)
            .union(windowCoveragePausedScreenIDs)

        // 电池暂停期间：只记录前台状态变化，不实际暂停/恢复壁纸
        // 壁纸已由电池全局暂停，恢复时会根据当前 foregroundPausedScreenIDs 重新施加前台暂停
        guard !batteryPauseRequested else {
            // 前台原因解除的屏：记账已更新，实际恢复推迟到插电时执行
            let releasedIDs = previouslyPausedIDs.subtracting(newForegroundPausedIDs)
            deferOrResumeScreens(releasedIDs, blockedByOtherReasons: stillBlocked)
            return
        }

        // 恢复不再被前台应用覆盖的屏幕
        let screenIDsToResume = previouslyPausedIDs.subtracting(newForegroundPausedIDs)
        if !screenIDsToResume.isEmpty, !isInDisplayTransitionGrace {
            deferOrResumeScreens(screenIDsToResume, blockedByOtherReasons: stillBlocked)
        }

        // 暂停新被前台应用覆盖的屏幕
        let screenIDsToPause = newForegroundPausedIDs.subtracting(previouslyPausedIDs)
        if !screenIDsToPause.isEmpty {
            applyPerScreenForegroundPause(screenIDs: screenIDsToPause)
        }
    }

    /// 按屏幕施加前台暂停
    private func applyPerScreenForegroundPause(screenIDs: Set<String>) {
        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared

        for screenID in screenIDs {
            // 暂停原生视频壁纸
            if videoManager.isVideoWallpaperActive {
                for screen in NSScreen.screens where screen.wallpaperScreenIdentifier == screenID {
                    if !videoManager.isPaused(on: screen) &&
                        !fullscreenAutoPausedScreenIDs.contains(screenID) &&
                        !windowCoveragePausedScreenIDs.contains(screenID) {
                        videoManager.pauseWallpaper(for: screen, persistAsUserRequest: false)
                    }
                    break
                }
            }

            // 暂停外部引擎
            if weBridge.isControllingExternalEngine && weBridge.isManaging(screenID: screenID) {
                weBridge.pauseWallpaper(for: screenID, reason: "foreground")
            }
        }
    }

    /// 按屏幕恢复前台暂停
    private func applyPerScreenForegroundResume(screenIDs: Set<String>) {
        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared

        for screenID in screenIDs {
            // 恢复原生视频壁纸（排除全屏暂停 + 窗口覆盖比例暂停）
            if videoManager.isVideoWallpaperActive {
                for screen in NSScreen.screens where screen.wallpaperScreenIdentifier == screenID {
                    if !fullscreenAutoPausedScreenIDs.contains(screenID) &&
                        !inactiveDisplayPausedScreenIDs.contains(screenID) &&
                        !windowCoveragePausedScreenIDs.contains(screenID) {
                        videoManager.resumeWallpaper(for: screen, persistAsUserRequest: false)
                    }
                    break
                }
            }

            // 恢复外部引擎（排除窗口覆盖比例暂停）
            if weBridge.isControllingExternalEngine &&
                weBridge.isManaging(screenID: screenID) &&
                !inactiveDisplayPausedScreenIDs.contains(screenID) &&
                !windowCoveragePausedScreenIDs.contains(screenID) {
                weBridge.resumeWallpaper(for: screenID)
            }
        }
    }

    /// 在后台队列查找前台应用覆盖了哪些屏幕。
    /// 主线程只负责提供 frontmost PID 与屏幕 frame 快照。
    nonisolated private static func foregroundAppCoveredScreenIDs(
        frontmostPID: pid_t,
        screenFrames: [String: CGRect]
    ) -> Set<String> {
        guard !screenFrames.isEmpty else { return [] }
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let desktopFrame = screenFrames.values.reduce(CGRect.null) { $0.union($1) }
        var coveredScreenIDs = Set<String>()

        // 找到前台应用的所有可见窗口
        let appWindows = windowList.filter { window in
            let ownerPID: pid_t
            if let value = window[kCGWindowOwnerPID as String] as? pid_t {
                ownerPID = value
            } else if let value = window[kCGWindowOwnerPID as String] as? Int {
                ownerPID = pid_t(value)
            } else {
                return false
            }
            guard ownerPID == frontmostPID else { return false }
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0 else { return false }
            guard let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0 else { return false }
            return true
        }

        guard !appWindows.isEmpty else { return [] }

        // 检查这些窗口覆盖了哪些屏幕
        for (screenID, screenFrame) in screenFrames {
            let screenArea = screenFrame.width * screenFrame.height
            var isCovered = false

            for window in appWindows {
                let rawBounds: CGRect
                if let boundsDict = window[kCGWindowBounds as String] as? [String: Any],
                   let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                    rawBounds = rect
                } else if let boundsDict = window[kCGWindowBounds as String] as? [String: CGFloat] {
                    rawBounds = CGRect(
                        x: boundsDict["X"] ?? 0,
                        y: boundsDict["Y"] ?? 0,
                        width: boundsDict["Width"] ?? 0,
                        height: boundsDict["Height"] ?? 0
                    )
                } else {
                    continue
                }
                let bounds = Self.normalizedWindowBounds(
                    rawBounds,
                    screenFrames: screenFrames,
                    desktopFrame: desktopFrame
                )

                // 检查窗口是否覆盖了该屏幕的大部分区域
                let intersection = bounds.intersection(screenFrame)
                guard !intersection.isNull, !intersection.isEmpty else { continue }

                let coveredArea = intersection.width * intersection.height
                // 窗口覆盖屏幕 >= 30% 面积视为"覆盖"（低于全屏检测的 95%，因为普通窗口通常不会全屏）
                if coveredArea >= screenArea * 0.3 {
                    isCovered = true
                    break
                }
            }

            if isCovered {
                coveredScreenIDs.insert(screenID)
            }
        }

        return coveredScreenIDs
    }

    @objc private func handleActiveSpaceChange() {
        guard !VideoWallpaperManager.shared.isScreenLocked else { return }

        // Space 切换时 frontmostApplication 可能不变（同一 app 在多个 Space 都有窗口），
        // 因此 NSWorkspace.didActivateApplicationNotification 不会触发；
        // 但每个 Space 可见的窗口集合不同，必须显式重跑前台覆盖检测，
        // 否则 Space 1 上"被前台 app 覆盖→暂停"的屏幕状态会一直挂着，
        // 切到 Space 2（无覆盖）也不恢复；反向也一样：Space 1 在播，
        // 切到 Space 2 有覆盖也不暂停。
        if pauseWhenOtherAppForeground {
            handleAppActivationChange()
        }

        if pauseInactiveDisplays {
            reevaluateInactiveDisplayPause()
        }

        // Space 切换（进出全屏）时立即重新检测，不等 3s 轮询
        if pauseWhenFullscreenCovers {
            checkAndApply()
        }

        if pauseWhenWindowCoverage && AXIsProcessTrusted() {
            checkWindowCoverageAX()
        } else if pauseWhenWindowCoverage && !pauseWhenFullscreenCovers && !pauseWhenOtherAppForeground {
            // 无 AX 路径回退：仅在没有其它 timer 触发项时主动跑一次 fallback。
            checkAndApply()
        }
    }

    /// 检查前台是否是非本应用且非 Finder 的其他应用（全局判断，供旧逻辑兼容）
    private func isOtherAppInForeground() -> Bool {
        guard let frontmostApp = NSWorkspace.shared.frontmostApplication else { return false }
        return WallpaperAutoPauseApplicationIdentity.shouldInspectForeground(frontmostApp.bundleIdentifier)
    }

    private var cachedRunningApplicationIdentities: [(bundleIdentifier: String?, processIdentifier: pid_t)]?
    private var cachedRunningApplicationsUpdatedAt: TimeInterval = 0
    private static let runningApplicationsCacheTTL: TimeInterval = 5.0

    /// Capture app identities once on the main actor for each existing window
    /// check. Caches `NSWorkspace.runningApplications` across polls (invalidated
    /// immediately on app launch/terminate notifications, with a short TTL safety
    /// net) to avoid synchronous LaunchServices XPC on every auto-pause tick.
    private func autoPauseExcludedProcessIDs() -> Set<pid_t> {
        let now = ProcessInfo.processInfo.systemUptime
        let applications: [(bundleIdentifier: String?, processIdentifier: pid_t)]
        if let cached = cachedRunningApplicationIdentities,
           now - cachedRunningApplicationsUpdatedAt < Self.runningApplicationsCacheTTL {
            applications = cached
        } else {
            let fresh = NSWorkspace.shared.runningApplications.map {
                (bundleIdentifier: $0.bundleIdentifier, processIdentifier: $0.processIdentifier)
            }
            cachedRunningApplicationIdentities = fresh
            cachedRunningApplicationsUpdatedAt = now
            applications = fresh
        }
        return WallpaperAutoPauseApplicationIdentity.excludedProcessIDs(
            applications: applications,
            currentProcessIdentifier: ProcessInfo.processInfo.processIdentifier,
            rendererProcessIDs: WallpaperEngineXBridge.shared.autoPauseRendererProcessIDs
        )
    }

    /// 后台 CGWindowList 可能晚于一次 renderer 换代返回。不能用旧 PID 排除表
    /// 把刚启动的新 renderer 当遮挡窗口；丢弃旧快照，由设置出口或轮询重取。
    private func isWindowSnapshotCurrent(excluding processIDs: Set<pid_t>) -> Bool {
        canApplyAutomaticPlayback && autoPauseExcludedProcessIDs() == processIDs
    }

    private var isForegroundPauseSuppressed: Bool {
        guard let suppressForegroundPauseUntil else { return false }
        if Date() < suppressForegroundPauseUntil {
            return true
        }
        self.suppressForegroundPauseUntil = nil
        return false
    }

    /// 检测被全屏窗口覆盖的屏幕 ID（可在后台线程调用）。
    /// 通过 CGWindowList 检测 layer 0 且覆盖屏幕绝大部分区域的窗口。
    /// 排除本应用自身的渲染窗口（如 wallpaper-wgpu 的 Metal 窗口）。
    ///
    /// - Parameter screenFrames: 主线程快照的 `screenID → frame` 映射；
    ///   后台禁止再读 `NSScreen.screens`（多显示器下会漏外接屏）。
    nonisolated private static func fullscreenCoveredScreenIDs(in screenFrames: [String: CGRect], excluding excludedProcessIDs: Set<pid_t>) -> Set<String> {
        guard !screenFrames.isEmpty else { return [] }
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let desktopFrame = screenFrames.values.reduce(CGRect.null) { $0.union($1) }
        var coveredIDs = Set<String>()

        for window in windowList {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0 else { continue }

            // 跳过本应用窗口（wallpaper-wgpu / WKWebView 桌面渲染层）
            let ownerPID: pid_t?
            if let pid = window[kCGWindowOwnerPID as String] as? pid_t {
                ownerPID = pid
            } else if let pid = window[kCGWindowOwnerPID as String] as? Int {
                ownerPID = pid_t(pid)
            } else {
                ownerPID = nil
            }
            guard let ownerPID,
                  WallpaperAutoPauseApplicationIdentity.isForeignContentWindow(
                      ownerPID: ownerPID, layer: layer, alpha: alpha, excluding: excludedProcessIDs
                  ) else { continue }

            let rawBounds: CGRect
            if let boundsDict = window[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                rawBounds = rect
            } else if let boundsDict = window[kCGWindowBounds as String] as? [String: CGFloat] {
                rawBounds = CGRect(
                    x: boundsDict["X"] ?? 0,
                    y: boundsDict["Y"] ?? 0,
                    width: boundsDict["Width"] ?? 0,
                    height: boundsDict["Height"] ?? 0
                )
            } else {
                continue
            }

            let bounds = normalizedWindowBounds(rawBounds, screenFrames: screenFrames, desktopFrame: desktopFrame)

            // 按实际相交面积判断；不能只比宽高，否则同尺寸多屏会误伤未覆盖的那块。
            for (screenID, screenFrame) in screenFrames {
                if coveredIDs.contains(screenID) { continue }
                let intersection = bounds.intersection(screenFrame)
                guard !intersection.isNull, !intersection.isEmpty else { continue }

                let coveredArea = intersection.width * intersection.height
                let screenArea = screenFrame.width * screenFrame.height
                guard screenArea > 0 else { continue }
                if coveredArea >= screenArea * 0.95 &&
                   intersection.width >= screenFrame.width * 0.95 &&
                   intersection.height >= screenFrame.height * 0.95 {
                    coveredIDs.insert(screenID)
                }
            }
        }
        return coveredIDs
    }

    nonisolated private static func captureWindowSnapshot(
        screenFrames: [String: CGRect],
        excluding excludedProcessIDs: Set<pid_t>,
        effectOverlayProcessIDs: Set<pid_t> = []
    ) -> WindowSnapshot? {
        let screenRects = Array(screenFrames.values)
        let desktopFrame = screenRects.reduce(CGRect.null) { $0.union($1) }

        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        // 关屏/唤醒瞬间系统偶发返回空列表；当作无效快照丢弃，避免把覆盖率误算成 0。
        guard !windowList.isEmpty else { return nil }

        let windows = windowList.compactMap { window -> WindowSnapshot.Window? in
            let pid: pid_t
            if let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t {
                pid = ownerPID
            } else if let ownerPID = window[kCGWindowOwnerPID as String] as? Int {
                pid = pid_t(ownerPID)
            } else {
                return nil
            }

            guard let layer = window[kCGWindowLayer as String] as? Int,
                  let alpha = window[kCGWindowAlpha as String] as? Double,
                  let boundsDict = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                return nil
            }

            return WindowSnapshot.Window(
                pid: pid,
                layer: layer,
                alpha: alpha,
                bounds: normalizedWindowBounds(bounds, screenFrames: screenFrames, desktopFrame: desktopFrame)
            )
        }

        return WindowSnapshot(
            screenFrames: screenFrames,
            windows: windows,
            excludedProcessIDs: excludedProcessIDs,
            effectOverlayProcessIDs: effectOverlayProcessIDs
        )
    }

    /// 找出当前有第三方关窗特效叠层（如 Exit `OverlayPanel`, layer=25）在屏播放的屏幕集合。
    nonisolated private static func windowEffectOverlayActiveScreenIDs(in snapshot: WindowSnapshot) -> Set<String> {
        guard !snapshot.effectOverlayProcessIDs.isEmpty else { return [] }
        var activeScreenIDs = Set<String>()
        for window in snapshot.windows {
            guard WallpaperAutoPauseApplicationIdentity.isActiveWindowEffectOverlayWindow(
                ownerPID: window.pid,
                layer: window.layer,
                alpha: window.alpha,
                width: Double(window.bounds.width),
                height: Double(window.bounds.height),
                effectOverlayProcessIDs: snapshot.effectOverlayProcessIDs
            ) else { continue }
            for (screenID, screenFrame) in snapshot.screenFrames {
                let intersection = window.bounds.intersection(screenFrame)
                if !intersection.isNull, !intersection.isEmpty {
                    activeScreenIDs.insert(screenID)
                }
            }
        }
        return activeScreenIDs
    }

    /// 判断覆盖快照是否可信。
    /// 关屏再亮瞬间，CGWindowList 有时只剩桌面层 / 本应用窗口，内容窗口会短暂消失；
    /// 若此时仍有"覆盖暂停"在追踪，应视快照不可信，禁止据此 resume。
    private func isCoverageSnapshotReliable(
        _ snapshot: WindowSnapshot,
        previouslyCoveredScreenIDs: Set<String>
    ) -> Bool {
        guard !previouslyCoveredScreenIDs.isEmpty else { return true }

        let hasForeignContentWindow = snapshot.windows.contains { window in
            window.isVisibleContentWindow(excluding: snapshot.excludedProcessIDs)
        }
        if hasForeignContentWindow { return true }

        // 仍处于宽限或唤醒后重检轮次未耗尽：空外应用窗口更可能是瞬态假象。
        if isInDisplayTransitionGrace || remainingPostDisplayTransitionPasses > 0 {
            return false
        }
        // 重检全部完成后仍无外应用窗口 → 接受为真实桌面可见。
        return true
    }



    nonisolated private static func windowCoverageRatios(in snapshot: WindowSnapshot) -> [String: CGFloat] {
        var ratios: [String: CGFloat] = [:]

        for (screenID, screenFrame) in snapshot.screenFrames {
            let candidateRects = snapshot.windows.compactMap { window -> CGRect? in
                guard window.isVisibleContentWindow(excluding: snapshot.excludedProcessIDs) else { return nil }
                let intersection = window.bounds.intersection(screenFrame)
                guard !intersection.isNull, !intersection.isEmpty else { return nil }
                return intersection
            }

            ratios[screenID] = unionCoverageRatio(
                screenFrame: screenFrame,
                candidateRects: candidateRects
            )
        }

        return ratios
    }

    /// Exact rectangle union coverage ratio for the AX-authorized path.
    nonisolated private static func unionCoverageRatio(
        screenFrame: CGRect,
        candidateRects: [CGRect]
    ) -> CGFloat {
        let screenArea = screenFrame.width * screenFrame.height
        guard !candidateRects.isEmpty, screenArea > 0 else { return 0 }

        let clipped = candidateRects.compactMap { rect -> CGRect? in
            let intersection = rect.intersection(screenFrame)
            guard !intersection.isNull, !intersection.isEmpty else { return nil }
            return intersection
        }
        guard !clipped.isEmpty else { return 0 }

        var xCoords = Set<CGFloat>()
        for rect in clipped {
            xCoords.insert(rect.minX)
            xCoords.insert(rect.maxX)
        }

        let sortedX = xCoords.sorted()
        guard sortedX.count >= 2 else { return 0 }

        var unionArea: CGFloat = 0
        for index in 0..<(sortedX.count - 1) {
            let xLeft = sortedX[index]
            let xRight = sortedX[index + 1]
            let stripWidth = xRight - xLeft
            guard stripWidth > 0 else { continue }

            let yIntervals = clipped.compactMap { rect -> (CGFloat, CGFloat)? in
                guard rect.minX <= xLeft, rect.maxX >= xRight else { return nil }
                return (rect.minY, rect.maxY)
            }

            unionArea += stripWidth * mergedIntervalLength(yIntervals)
        }

        return min(max(unionArea / screenArea, 0), 1)
    }

    nonisolated private static func mergedIntervalLength(_ intervals: [(CGFloat, CGFloat)]) -> CGFloat {
        guard !intervals.isEmpty else { return 0 }

        let sorted = intervals.sorted { $0.0 < $1.0 }
        var total: CGFloat = 0
        var currentStart = sorted[0].0
        var currentEnd = sorted[0].1

        for index in 1..<sorted.count {
            let (start, end) = sorted[index]
            if start <= currentEnd {
                currentEnd = max(currentEnd, end)
            } else {
                total += currentEnd - currentStart
                currentStart = start
                currentEnd = end
            }
        }

        total += currentEnd - currentStart
        return total
    }



    /// 将 CGWindow bounds（左上原点）与 AppKit screen frames（左下原点）对齐。
    /// 以各屏相交总面积较大者为准，兼容内建/外接混排与主屏不在左下角的布局。
    nonisolated private static func normalizedWindowBounds(
        _ bounds: CGRect,
        screenFrames: [String: CGRect],
        desktopFrame: CGRect
    ) -> CGRect {
        guard !desktopFrame.isNull else { return bounds }
        let flippedBounds = CGRect(
            x: bounds.origin.x,
            y: desktopFrame.maxY - bounds.origin.y - bounds.height,
            width: bounds.width,
            height: bounds.height
        )

        func totalIntersectionArea(for candidate: CGRect) -> CGFloat {
            screenFrames.values.reduce(CGFloat.zero) { total, frame in
                let intersection = candidate.intersection(frame)
                guard !intersection.isNull, !intersection.isEmpty else { return total }
                return total + intersection.width * intersection.height
            }
        }

        return totalIntersectionArea(for: flippedBounds) > totalIntersectionArea(for: bounds) ? flippedBounds : bounds
    }

    /// 兼容仍传入 `[NSScreen]` 的前台覆盖检测路径。
    nonisolated private static func normalizedWindowBounds(
        _ bounds: CGRect,
        screens: [NSScreen],
        desktopFrame: CGRect
    ) -> CGRect {
        let frames = screens.reduce(into: [String: CGRect]()) { result, screen in
            result[screen.wallpaperScreenIdentifier] = screen.frame
        }
        return normalizedWindowBounds(bounds, screenFrames: frames, desktopFrame: desktopFrame)
    }

    private func isStableFullscreenTransition(to screenIDs: Set<String>) -> Bool {
        if pendingFullscreenCoveredScreenIDs == screenIDs {
            pendingFullscreenSampleCount += 1
        } else {
            pendingFullscreenCoveredScreenIDs = screenIDs
            pendingFullscreenSampleCount = 1
        }

        guard pendingFullscreenSampleCount >= requiredStableFullscreenSamples else {
            return false
        }

        pendingFullscreenCoveredScreenIDs = nil
        pendingFullscreenSampleCount = 0
        return true
    }

    /// 按屏幕 ID 暂停原生视频 + WE，返回本次真正触发了暂停动作的屏幕集合。
    private func pauseScreens(byIDs screenIDs: Set<String>) -> Set<String> {
        guard !screenIDs.isEmpty else { return [] }
        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared
        var pausedScreenIDs = Set<String>()

        for screenID in screenIDs {
            var didPause = false

            // 原生视频：按屏 pause
            if videoManager.isVideoWallpaperActive,
               let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
               !videoManager.isPaused(on: screen) {
                videoManager.pauseWallpaper(for: screen, persistAsUserRequest: false)
                didPause = true
            }

            // WE scene/web：按屏 SIGSTOP / IPC pause（与前台覆盖、窗口覆盖路径一致）
            if weBridge.isControllingExternalEngine, weBridge.isManaging(screenID: screenID) {
                weBridge.pauseWallpaper(for: screenID, reason: "fullscreen")
                didPause = true
            }

            if didPause {
                pausedScreenIDs.insert(screenID)
            }
        }

        return pausedScreenIDs
    }

    /// 恢复指定屏幕 ID 列表的动态壁纸（原生视频 + WE）
    private func resumeScreens(byIDs screenIDs: Set<String>) {
        guard !screenIDs.isEmpty else { return }
        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared

        if videoManager.isVideoWallpaperActive {
            for screen in NSScreen.screens where screenIDs.contains(screen.wallpaperScreenIdentifier) {
                videoManager.resumeWallpaper(for: screen, persistAsUserRequest: false)
            }
        }

        if weBridge.isControllingExternalEngine {
            for screenID in screenIDs where weBridge.isManaging(screenID: screenID) {
                weBridge.resumeWallpaper(for: screenID)
            }
        }
    }

    /// 按屏恢复的统一入口：电池全局暂停期间把实际恢复推迟到插电时执行。
    /// 电池期间各差量检测的「原因解除」事件照常维护记账集合，但播放器仍被
    /// 全局暂停压住；若此时直接消费差量记账，插电后这些屏将没有恢复路径。
    private func deferOrResumeScreens(
        _ screenIDs: Set<String>,
        blockedByOtherReasons: Set<String> = []
    ) {
        let resumable = screenIDs.subtracting(blockedByOtherReasons)
        guard !resumable.isEmpty else { return }
        if hasActiveGlobalPauseReason {
            deferredResumeScreenIDsAfterBattery.formUnion(resumable)
        } else {
            resumeScreens(byIDs: resumable)
        }
    }

    private func syncForegroundPauseRequest() {
        guard pauseWhenOtherAppForeground else {
            // 关闭前台暂停时：恢复所有被前台暂停的屏幕
            if !foregroundPausedScreenIDs.isEmpty {
                let pausedIDs = foregroundPausedScreenIDs
                foregroundPausedScreenIDs.removeAll()
                notifyRotationSchedulerOfTrackingChange()
                // 电池暂停期间不实际恢复（推迟到插电时执行）
                let stillBlocked = fullscreenAutoPausedScreenIDs
                    .union(inactiveDisplayPausedScreenIDs)
                    .union(windowCoveragePausedScreenIDs)
                deferOrResumeScreens(pausedIDs, blockedByOtherReasons: stillBlocked)
            }
            return
        }
        handleAppActivationChange()
    }

    private func syncInactiveDisplayPauseRequest() {
        guard pauseInactiveDisplays else {
            clearInactiveDisplayPause()
            return
        }
        updateActiveDisplayEventMonitoring()
        reevaluateInactiveDisplayPause()
    }

    private func updateActiveDisplayEventMonitoring() {
        guard pauseInactiveDisplays else {
            for monitor in activeDisplayEventMonitors {
                NSEvent.removeMonitor(monitor)
            }
            activeDisplayEventMonitors.removeAll()
            return
        }
        guard activeDisplayEventMonitors.isEmpty else { return }

        let mask: NSEvent.EventTypeMask = [
            .mouseMoved,
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
            .scrollWheel
        ]

        if let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reevaluateInactiveDisplayPause()
            }
        }) {
            activeDisplayEventMonitors.append(globalMonitor)
        }

        if let localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: mask,
            handler: { [weak self] event in
            Task { @MainActor [weak self] in
                self?.reevaluateInactiveDisplayPause()
            }
            return event
        }) {
            activeDisplayEventMonitors.append(localMonitor)
        }
    }

    private func clearInactiveDisplayPause() {
        activeDisplayScreenID = nil
        guard !inactiveDisplayPausedScreenIDs.isEmpty else { return }

        let screenIDs = inactiveDisplayPausedScreenIDs
        let manuallyPausedScreenIDs = inactiveDisplayManuallyPausedScreenIDs
        inactiveDisplayPausedScreenIDs.removeAll()
        inactiveDisplayManuallyPausedScreenIDs.removeAll()
        notifyRotationSchedulerOfTrackingChange()

        let blockedByOtherReasons = foregroundPausedScreenIDs
            .union(fullscreenAutoPausedScreenIDs)
            .union(windowCoveragePausedScreenIDs)
        let candidates = screenIDs
            .subtracting(manuallyPausedScreenIDs)
            .subtracting(blockedByOtherReasons)
        // 电池暂停期间播放器被全局暂停压住，恢复推迟到插电时执行
        deferOrResumeScreens(candidates)
    }

    private func reevaluateInactiveDisplayPause() {
        guard canApplyAutomaticPlayback else { return }
        guard pauseInactiveDisplays else { return }
        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared
        guard videoManager.isVideoWallpaperActive || weBridge.isControllingExternalEngine else { return }
        guard !videoManager.isScreenLocked else { return }
        guard let activeScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first else {
            return
        }

        let activeScreenID = activeScreen.wallpaperScreenIdentifier
        self.activeDisplayScreenID = activeScreenID

        var managedScreenIDs = Set(videoManager.activeScreens.map(\.wallpaperScreenIdentifier))
        for screen in NSScreen.screens where weBridge.isManaging(screen: screen) {
            managedScreenIDs.insert(screen.wallpaperScreenIdentifier)
        }
        guard !managedScreenIDs.isEmpty else { return }

        let desiredPausedIDs = managedScreenIDs.subtracting(Set([activeScreenID]))
        let previouslyPausedIDs = inactiveDisplayPausedScreenIDs
        let screenIDsToResume = previouslyPausedIDs.subtracting(desiredPausedIDs)
        let manuallyPausedScreenIDs = inactiveDisplayManuallyPausedScreenIDs
        if desiredPausedIDs != previouslyPausedIDs {
            inactiveDisplayPausedScreenIDs = desiredPausedIDs
            notifyRotationSchedulerOfTrackingChange()
        } else {
            inactiveDisplayPausedScreenIDs = desiredPausedIDs
        }
        inactiveDisplayManuallyPausedScreenIDs.subtract(screenIDsToResume)

        if !batteryPauseRequested {
            let blockedByOtherReasons = foregroundPausedScreenIDs
                .union(fullscreenAutoPausedScreenIDs)
                .union(windowCoveragePausedScreenIDs)
            deferOrResumeScreens(
                screenIDsToResume
                    .subtracting(manuallyPausedScreenIDs)
                    .subtracting(blockedByOtherReasons)
            )
        } else {
            // 电池期间非活动屏原因解除：记账已更新为当前状态，
            // 实际恢复推迟到插电时执行，否则插电后无恢复路径。
            let blockedByOtherReasons = foregroundPausedScreenIDs
                .union(fullscreenAutoPausedScreenIDs)
                .union(windowCoveragePausedScreenIDs)
            deferOrResumeScreens(
                screenIDsToResume
                    .subtracting(manuallyPausedScreenIDs)
                    .subtracting(blockedByOtherReasons)
            )
        }

        if batteryPauseRequested {
            // 电池全局暂停期间不重复控制播放器；恢复供电时会按当前策略重新施加。
            return
        }

        let newlyInactiveScreenIDs = desiredPausedIDs.subtracting(previouslyPausedIDs)
        let pausedByOtherAutomaticReasons = foregroundPausedScreenIDs
            .union(fullscreenAutoPausedScreenIDs)
            .union(windowCoveragePausedScreenIDs)

        for screenID in desiredPausedIDs {
            let shouldRecordManualPause = newlyInactiveScreenIDs.contains(screenID)
                && !pausedByOtherAutomaticReasons.contains(screenID)

            if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
               videoManager.hasActiveWallpaper(on: screen) {
                if videoManager.isPaused(on: screen) {
                    if shouldRecordManualPause {
                        inactiveDisplayManuallyPausedScreenIDs.insert(screenID)
                    }
                } else {
                    videoManager.pauseWallpaper(for: screen, persistAsUserRequest: false)
                }
            }

            if weBridge.isManaging(screenID: screenID) {
                if weBridge.isPaused(screenID: screenID) {
                    if shouldRecordManualPause {
                        inactiveDisplayManuallyPausedScreenIDs.insert(screenID)
                    }
                } else {
                    weBridge.pauseWallpaper(for: screenID, reason: "inactive-display")
                }
            }
        }
    }

    private func syncBatteryPauseRequest() {
        if pauseOnBatteryPower {
            PowerSourceMonitor.shared.startMonitoring()
        } else {
            PowerSourceMonitor.shared.stopMonitoring()
        }

        // 同步开关给系统壁纸扩展（覆盖启动、设置变更、策略重算等所有入口）。
        syncPauseOnBatteryToExtension()

        guard pauseOnBatteryPower else {
            batteryPauseRequested = false
            resumeFromGlobalPauseIfPossible()
            return
        }
        batteryPauseRequested = PowerSourceMonitor.shared.isOnBatteryPower
        if batteryPauseRequested {
            applyGlobalPauseIfNeeded()
        } else {
            resumeFromGlobalPauseIfPossible()
        }
    }

    /// 应用全局暂停（目前仅电池供电触发）
    /// 暂停所有正在播放的壁纸（原生视频 + 外部引擎），保存恢复所需的状态
    private func applyGlobalPauseIfNeeded() {
        guard canApplyAutomaticPlayback else { return }
        guard hasActiveGlobalPauseReason else { return }

        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared

        // ---- 外部引擎 ----
        if externalBatteryPause.requestPause(
            isManagingEngine: weBridge.isControllingExternalEngine,
            isPaused: weBridge.isExternalPaused
        ) {
            weBridge.pauseWallpaper(reason: "battery")
        }

        // ---- 原生视频 ----
        guard videoManager.isVideoWallpaperActive else {
            globalAutoPausedNativePlayingScreenIDs.removeAll()
            globalAutoPausedNativeManuallyPausedScreenIDs.removeAll()
            return
        }
        guard globalAutoPausedNativePlayingScreenIDs.isEmpty else { return }

        let managedScreenIDs = Set(videoManager.activeScreens.map(\.wallpaperScreenIdentifier))
        let playingScreenIDs = videoManager.playingScreenIDs
        guard !playingScreenIDs.isEmpty else { return }

        globalAutoPausedNativePlayingScreenIDs = playingScreenIDs
        globalAutoPausedNativeManuallyPausedScreenIDs = managedScreenIDs
            .subtracting(playingScreenIDs)
            .subtracting(fullscreenAutoPausedScreenIDs)
            .subtracting(foregroundPausedScreenIDs.intersection(managedScreenIDs))
            .subtracting(inactiveDisplayPausedScreenIDs.intersection(managedScreenIDs))
            .union(inactiveDisplayManuallyPausedScreenIDs.intersection(managedScreenIDs))

        if !videoManager.isPaused {
            videoManager.pauseWallpaper(persistAsUserRequest: false)
        }
    }

    /// 从全局暂停恢复（目前仅电池从 AC 恢复触发）
    /// 恢复时保留前台暂停的按屏幕状态
    private func resumeFromGlobalPauseIfPossible() {
        guard canApplyAutomaticPlayback else { return }
        guard !hasActiveGlobalPauseReason else { return }

        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared

        // ---- 外部引擎恢复 ----
        if externalBatteryPause.release() {
            if weBridge.isControllingExternalEngine, weBridge.isExternalPaused {
                weBridge.resumeWallpaper()
            }
            fullscreenAutoPausedExternalEngine = false

            // 恢复外部引擎后，按屏重新施加仍有效的暂停原因（全屏/前台/窗口覆盖）
            if weBridge.isControllingExternalEngine {
                let weStillNeedPause = fullscreenCoveredScreenIDs
                    .union(foregroundPausedScreenIDs)
                    .union(inactiveDisplayPausedScreenIDs)
                    .union(windowCoveragePausedScreenIDs)
                for screenID in weStillNeedPause where weBridge.isManaging(screenID: screenID) {
                    weBridge.pauseWallpaper(for: screenID, reason: "battery-release-reapply")
                }
                // 全屏覆盖的 WE 屏记入 fullscreenAutoPausedScreenIDs，便于后续差量恢复
                let weFullscreen = fullscreenCoveredScreenIDs.filter { weBridge.isManaging(screenID: $0) }
                fullscreenAutoPausedScreenIDs.formUnion(weFullscreen)
            }
        }

        // ---- 原生视频恢复 ----
        guard !globalAutoPausedNativePlayingScreenIDs.isEmpty else {
            globalAutoPausedNativeManuallyPausedScreenIDs.removeAll()
            return
        }
        guard videoManager.isVideoWallpaperActive else {
            globalAutoPausedNativePlayingScreenIDs.removeAll()
            globalAutoPausedNativeManuallyPausedScreenIDs.removeAll()
            return
        }

        let managedScreenIDs = Set(videoManager.activeScreens.map(\.wallpaperScreenIdentifier))
        let coveredManagedScreenIDs = fullscreenCoveredScreenIDs.intersection(managedScreenIDs)
        // 电池恢复时，保留：手动暂停的屏幕 + 全屏覆盖的屏幕 + 前台暂停的屏幕 + 窗口覆盖比例暂停的屏幕
        // 前台/窗口覆盖暂停使用当前状态（电池期间可能已变化）
        let currentForegroundNativePausedIDs = foregroundPausedScreenIDs.intersection(managedScreenIDs)
        let currentInactiveDisplayPausedIDs = inactiveDisplayPausedScreenIDs.intersection(managedScreenIDs)
        let currentWindowCoverageNativePausedIDs = windowCoveragePausedScreenIDs.intersection(managedScreenIDs)
        let screenIDsToKeepPaused = globalAutoPausedNativeManuallyPausedScreenIDs
            .union(coveredManagedScreenIDs)
            .union(currentForegroundNativePausedIDs)
            .union(currentInactiveDisplayPausedIDs)
            .union(currentWindowCoverageNativePausedIDs)

        if videoManager.isPaused {
            videoManager.resumeWallpaper(persistAsUserRequest: false)
        }

        // 重新暂停需要保持暂停的屏幕
        for screen in NSScreen.screens where screenIDsToKeepPaused.contains(screen.wallpaperScreenIdentifier) {
            videoManager.pauseWallpaper(for: screen, persistAsUserRequest: false)
        }

        fullscreenAutoPausedScreenIDs = coveredManagedScreenIDs
            .subtracting(globalAutoPausedNativeManuallyPausedScreenIDs)
        globalAutoPausedNativePlayingScreenIDs.removeAll()
        globalAutoPausedNativeManuallyPausedScreenIDs.removeAll()

        // 电池期间被推迟的按屏恢复（插入电池时已不在播、后来暂停原因又解除的屏）。
        // 这些屏不在全局快照里，若不在这里补恢复，插电后会永久停在暂停状态。
        let deferredScreenIDs = deferredResumeScreenIDsAfterBattery
        deferredResumeScreenIDsAfterBattery.removeAll()
        if !deferredScreenIDs.isEmpty {
            resumeScreens(byIDs: deferredScreenIDs)
        }
    }

    /// 是否存在全局暂停原因（电池供电）
    /// 注意：前台暂停现在是按屏幕的，不在这里判断
    private var hasActiveGlobalPauseReason: Bool {
        batteryPauseRequested
    }

    /// 轮换调度器查询：当前被任一自动暂停原因（前台 / 非活动屏 / 全屏覆盖 /
    /// 窗口覆盖比例）压住的按屏集合。电池全局暂停走调度器自己的
    /// `isBatteryRotationSuspended`，不在该集合里重复记账。
    /// 与播放实际状态解耦——电池期间记账照常维护，调度器据此判断「恢复轮换
    /// 后该屏会不会立刻被压住」。
    var autoPausedScreenIDsForRotation: Set<String> {
        foregroundPausedScreenIDs
            .union(inactiveDisplayPausedScreenIDs)
            .union(fullscreenAutoPausedScreenIDs)
            .union(windowCoveragePausedScreenIDs)
    }

    /// 自动暂停记账集合发生变化时通知轮换调度器重排定时器。
    /// 只发进程内通知（调度器在 Helper 进程内），频率由各检测路径天然节流。
    private func notifyRotationSchedulerOfTrackingChange() {
        NotificationCenter.default.post(
            name: Self.autoPauseTrackingDidChangeNotification,
            object: nil
        )
    }

    // MARK: - AXObserver for Window Moves/Resizes

    private func setupAXObserver(for pid: pid_t) {
        stopAXObserver()
        guard AXIsProcessTrusted() else { return }

        var observer: AXObserver?
        let err = AXObserverCreate(pid, { (axObserver, axElement, notification, refcon) in
            let now = CFAbsoluteTimeGetCurrent()
            DynamicWallpaperAutoPauseManager.axCallbackLock.lock()
            if now - DynamicWallpaperAutoPauseManager.lastAXCallbackSignalTime < DynamicWallpaperAutoPauseManager.axCallbackSignalThrottle {
                DynamicWallpaperAutoPauseManager.axCallbackLock.unlock()
                return
            }
            DynamicWallpaperAutoPauseManager.lastAXCallbackSignalTime = now
            DynamicWallpaperAutoPauseManager.axCallbackLock.unlock()

            guard let refcon = refcon else { return }
            let manager = Unmanaged<DynamicWallpaperAutoPauseManager>.fromOpaque(refcon).takeUnretainedValue()

            var pidValue: pid_t = 0
            AXUIElementGetPid(axElement, &pidValue)
            let elementPid = pidValue

            // Hop to @MainActor before touching manager state. The coalescer
            // provides the 200ms leading gate and 500ms trailing correction.
            Task { @MainActor [weak manager] in
                guard let manager = manager else { return }
                manager.signalWindowCoverageCheck()
                if elementPid > 0 {
                    manager.checkForegroundCoverage(pid: elementPid)
                }
            }
        }, &observer)

        guard err == .success, let axObserver = observer else {
            return
        }

        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        var notifications: [String] = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXWindowCreatedNotification
        ]
        // Exit 等关窗特效工具依赖前台应用的 AXUIElementDestroyed 触发关闭动画；
        // 它们运行时不向 appElement 挂 AXUIElementDestroyed，避免子控件销毁风暴与关窗瞬间抢通道。
        if !isWindowEffectOverlayAppRunning() {
            notifications.append(kAXUIElementDestroyedNotification)
        }
        for notification in notifications {
            AXObserverAddNotification(axObserver, appElement, notification as CFString, refcon)
        }
        self.registeredAXNotifications = notifications

        self.axObserver = axObserver
        self.currentAXElement = appElement

        let runLoopSource = AXObserverGetRunLoopSource(axObserver)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
        self.axObserverRunLoopSource = runLoopSource
    }

    private func stopAXObserver() {
        windowCoverageCoalescer.cancel()

        if let axObserver = axObserver, let appElement = currentAXElement {
            for notification in registeredAXNotifications {
                AXObserverRemoveNotification(axObserver, appElement, notification as CFString)
            }
        }
        registeredAXNotifications.removeAll()

        if let runLoopSource = axObserverRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
        }

        self.axObserver = nil
        self.axObserverRunLoopSource = nil
        self.currentAXElement = nil
    }

    private func windowEffectOverlayProcessIDs() -> Set<pid_t> {
        WallpaperAutoPauseApplicationIdentity.windowEffectOverlayProcessIDs(
            applications: NSWorkspace.shared.runningApplications.map {
                (bundleIdentifier: $0.bundleIdentifier, processIdentifier: $0.processIdentifier)
            }
        )
    }

    private func isWindowEffectOverlayAppRunning() -> Bool {
        !windowEffectOverlayProcessIDs().isEmpty
    }

    private func cancelPendingWindowCoverageResume(for screenIDs: Set<String>? = nil) {
        if let screenIDs {
            for screenID in screenIDs {
                pendingWindowCoverageResumeSinceByScreenID.removeValue(forKey: screenID)
            }
            if pendingWindowCoverageResumeSinceByScreenID.isEmpty {
                pendingWindowCoverageResumeWorkItem?.cancel()
                pendingWindowCoverageResumeWorkItem = nil
            }
        } else {
            pendingWindowCoverageResumeSinceByScreenID.removeAll()
            pendingWindowCoverageResumeWorkItem?.cancel()
            pendingWindowCoverageResumeWorkItem = nil
        }
    }

    private func schedulePendingWindowCoverageResumeRecheck(after delay: TimeInterval) {
        pendingWindowCoverageResumeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingWindowCoverageResumeWorkItem = nil
            guard self.pauseWhenWindowCoverage,
                  !self.pendingWindowCoverageResumeSinceByScreenID.isEmpty else {
                return
            }
            if AXIsProcessTrusted() {
                self.checkWindowCoverageAX()
            } else {
                self.checkWindowCoverage()
            }
        }
        pendingWindowCoverageResumeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func signalWindowCoverageCheck() {
        guard pauseWhenWindowCoverage && AXIsProcessTrusted() else { return }
        windowCoverageCoalescer.signal()
    }

    private var normalizedWindowCoverageThreshold: CGFloat {
        CGFloat(max(0.30, min(1.0, windowCoveragePauseThreshold / 100.0)))
    }

    private func currentScreenFrames() -> [String: CGRect] {
        NSScreen.screens.reduce(into: [String: CGRect]()) { result, screen in
            result[screen.wallpaperScreenIdentifier] = screen.frame
        }
    }

    /// AX 授权路径：用 exact rectangle union 计算每屏覆盖率，并通过迟滞状态机应用结果。
    private func checkWindowCoverageAX() {
        guard pauseWhenWindowCoverage && AXIsProcessTrusted() else { return }
        let screenFrames = currentScreenFrames()
        guard !screenFrames.isEmpty else { return }
        let previouslyCovered = windowCoverageCoveredScreenIDs.union(windowCoveragePausedScreenIDs)
        let excludedProcessIDs = autoPauseExcludedProcessIDs()
        let effectOverlayProcessIDs = windowEffectOverlayProcessIDs()

        fullscreenDetectionQueue.async { [weak self, screenFrames, excludedProcessIDs, effectOverlayProcessIDs] in
            guard let self else { return }
            guard let snapshot = Self.captureWindowSnapshot(
                screenFrames: screenFrames,
                excluding: excludedProcessIDs,
                effectOverlayProcessIDs: effectOverlayProcessIDs
            ) else { return }
            let ratios = Self.windowCoverageRatios(in: snapshot)
            let effectOverlayActiveScreenIDs = Self.windowEffectOverlayActiveScreenIDs(in: snapshot)
            let screenIDs = Set(snapshot.screenFrames.keys)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.isWindowSnapshotCurrent(excluding: excludedProcessIDs) else { return }
                // 可靠性判断依赖 MainActor 上的宽限/重检状态，必须回主线程再判定。
                if !self.isCoverageSnapshotReliable(snapshot, previouslyCoveredScreenIDs: previouslyCovered) {
                    // 不可靠快照：保持已有暂停，并再施压一次（播放器可能刚被唤醒路径 play）。
                    self.reassertTrackedPauses()
                    return
                }
                self.applyWindowCoverageRatios(
                    ratios: ratios,
                    screenIDs: screenIDs,
                    allowResume: true,
                    hasWindowEffectOverlayApp: !effectOverlayProcessIDs.isEmpty,
                    effectOverlayActiveScreenIDs: effectOverlayActiveScreenIDs
                )
                self.consumePostDisplayTransitionPassIfNeeded()
            }
        }
    }

    private func applyWindowCoverageRatios(
        ratios: [String: CGFloat],
        screenIDs: Set<String>,
        allowResume: Bool = true,
        hasWindowEffectOverlayApp: Bool = false,
        effectOverlayActiveScreenIDs: Set<String> = []
    ) {
        guard canApplyAutomaticPlayback, pauseWhenWindowCoverage else { return }
        // 宽限期内允许 pause，禁止 resume：防止空/残缺窗口列表把覆盖暂停清掉。
        let canResume = allowResume && !isInDisplayTransitionGrace

        let pauseThreshold = normalizedWindowCoverageThreshold
        let resumeThreshold = max(0.20, pauseThreshold - Self.windowCoverageHysteresisGap)
        let idsToEvaluate = screenIDs
            .union(windowCoverageCoveredScreenIDs)
            .union(windowCoveragePausedScreenIDs)
        var nextDeferredRecheckDelay: TimeInterval?

        for screenID in idsToEvaluate {
            let ratio = ratios[screenID] ?? 0

            if ratio >= pauseThreshold {
                cancelPendingWindowCoverageResume(for: [screenID])
                windowCoverageCoveredScreenIDs.insert(screenID)
                if !windowCoveragePausedScreenIDs.contains(screenID), !hasActiveGlobalPauseReason {
                    applyWindowCoveragePause(screenID: screenID)
                    notifyRotationSchedulerOfTrackingChange()
                } else if windowCoveragePausedScreenIDs.contains(screenID), !hasActiveGlobalPauseReason {
                    // 已在暂停集合但播放器可能被唤醒路径拉起，强制再 pause
                    applyWindowCoveragePause(screenID: screenID)
                }
            } else if ratio >= resumeThreshold {
                // 滞回死区内不算低覆盖，清掉旧的延迟恢复计时避免后续真正关窗时误触安全上限。
                cancelPendingWindowCoverageResume(for: [screenID])
            } else if canResume {
                if windowCoveragePausedScreenIDs.contains(screenID) {
                    if hasWindowEffectOverlayApp {
                        let now = Date()
                        let firstLowCoverageAt = pendingWindowCoverageResumeSinceByScreenID[screenID] ?? now
                        let elapsed = now.timeIntervalSince(firstLowCoverageAt)
                        let isOverlayVisible = effectOverlayActiveScreenIDs.contains(screenID)
                        let withinHandoffGrace = elapsed < Self.windowEffectOverlayHandoffGrace
                        let withinSafetyCap = elapsed < Self.windowEffectOverlayMaxDeferDuration

                        if withinSafetyCap && (isOverlayVisible || withinHandoffGrace) {
                            pendingWindowCoverageResumeSinceByScreenID[screenID] = firstLowCoverageAt
                            let delay: TimeInterval = isOverlayVisible
                                ? Self.windowEffectOverlayRecheckInterval
                                : max(0.08, Self.windowEffectOverlayHandoffGrace - elapsed)
                            nextDeferredRecheckDelay = nextDeferredRecheckDelay.map { min($0, delay) } ?? delay
                            continue
                        }
                    }
                    cancelPendingWindowCoverageResume(for: [screenID])
                    windowCoverageCoveredScreenIDs.remove(screenID)
                    applyWindowCoverageResume(screenIDs: [screenID])
                    notifyRotationSchedulerOfTrackingChange()
                } else {
                    cancelPendingWindowCoverageResume(for: [screenID])
                    windowCoverageCoveredScreenIDs.remove(screenID)
                }
            }
        }

        if let nextDeferredRecheckDelay {
            schedulePendingWindowCoverageResumeRecheck(after: nextDeferredRecheckDelay)
        }
    }

    /// 可靠覆盖快照成功落地后，消耗一轮唤醒后强制重检配额。
    private func consumePostDisplayTransitionPassIfNeeded() {
        guard remainingPostDisplayTransitionPasses > 0 else { return }
        remainingPostDisplayTransitionPasses -= 1
    }

    private func applyWindowCoveragePause(screenID: String) {
        let videoManager = VideoWallpaperManager.shared
        let weBridge = WallpaperEngineXBridge.shared

        if videoManager.isVideoWallpaperActive,
           let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
           !videoManager.isPaused(on: screen) {
            videoManager.pauseWallpaper(for: screen, persistAsUserRequest: false)
        }

        if weBridge.isControllingExternalEngine, weBridge.isManaging(screenID: screenID) {
            weBridge.pauseWallpaper(for: screenID, reason: "window-coverage")
        }

        windowCoveragePausedScreenIDs.insert(screenID)
    }

    private func applyWindowCoverageResume(screenIDs: Set<String>) {
        guard !screenIDs.isEmpty else { return }
        windowCoveragePausedScreenIDs.subtract(screenIDs)
        guard !hasActiveGlobalPauseReason else {
            // 电池全局暂停期间：记账照常维护，实际恢复推迟到插电时统一执行。
            let stillPausedByOther = foregroundPausedScreenIDs
                .union(inactiveDisplayPausedScreenIDs)
                .union(fullscreenAutoPausedScreenIDs)
            deferOrResumeScreens(screenIDs.subtracting(stillPausedByOther))
            return
        }

        let stillPausedByOther = foregroundPausedScreenIDs
            .union(inactiveDisplayPausedScreenIDs)
            .union(fullscreenAutoPausedScreenIDs)
        let canResume = screenIDs.subtracting(stillPausedByOther)
        guard !canResume.isEmpty else { return }

        resumeScreens(byIDs: canResume)
        let weBridge = WallpaperEngineXBridge.shared
        if weBridge.isControllingExternalEngine {
            for sid in canResume where weBridge.isManaging(screenID: sid) {
                weBridge.resumeWallpaper(for: sid)
            }
        }
    }

    /// 无 AX fallback 路径：检测窗口覆盖比例，使用 exact union 和迟滞状态机。
    private func checkWindowCoverage() {
        guard pauseWhenWindowCoverage else { return }
        let screenFrames = currentScreenFrames()
        guard !screenFrames.isEmpty else { return }
        let previouslyCovered = windowCoverageCoveredScreenIDs.union(windowCoveragePausedScreenIDs)
        let excludedProcessIDs = autoPauseExcludedProcessIDs()
        let effectOverlayProcessIDs = windowEffectOverlayProcessIDs()

        fullscreenDetectionQueue.async { [weak self, screenFrames, excludedProcessIDs, effectOverlayProcessIDs] in
            guard let self else { return }
            guard let snapshot = Self.captureWindowSnapshot(
                screenFrames: screenFrames,
                excluding: excludedProcessIDs,
                effectOverlayProcessIDs: effectOverlayProcessIDs
            ) else { return }
            let ratios = Self.windowCoverageRatios(in: snapshot)
            let effectOverlayActiveScreenIDs = Self.windowEffectOverlayActiveScreenIDs(in: snapshot)
            let screenIDs = Set(snapshot.screenFrames.keys)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.isWindowSnapshotCurrent(excluding: excludedProcessIDs) else { return }
                if !self.isCoverageSnapshotReliable(snapshot, previouslyCoveredScreenIDs: previouslyCovered) {
                    self.reassertTrackedPauses()
                    return
                }
                self.applyWindowCoverageRatios(
                    ratios: ratios,
                    screenIDs: screenIDs,
                    allowResume: true,
                    hasWindowEffectOverlayApp: !effectOverlayProcessIDs.isEmpty,
                    effectOverlayActiveScreenIDs: effectOverlayActiveScreenIDs
                )
                self.consumePostDisplayTransitionPassIfNeeded()
            }
        }
    }

    /// 由 AXObserver 事件驱动调用：用当前前台 app 重新评估前台覆盖
    private func checkForegroundCoverage(pid: pid_t) {
        guard pauseWhenOtherAppForeground else { return }
        reevaluateForegroundCoverage()
    }

    /// 清除窗口覆盖暂停状态。
    /// 注意：关屏/唤醒过渡期禁止走这条路径（frontmost 可能短暂落到 Finder/本应用）。
    private func clearWindowCoveragePause() {
        guard !isInDisplayTransitionGrace else {
            reassertTrackedPauses()
            return
        }
        cancelPendingWindowCoverageResume()
        guard !windowCoveragePausedScreenIDs.isEmpty else { return }
        let toResume = windowCoveragePausedScreenIDs
        windowCoveragePausedScreenIDs.removeAll()
        windowCoverageCoveredScreenIDs.removeAll()
        notifyRotationSchedulerOfTrackingChange()
        let stillPaused = foregroundPausedScreenIDs
            .union(inactiveDisplayPausedScreenIDs)
            .union(fullscreenAutoPausedScreenIDs)
        deferOrResumeScreens(toResume, blockedByOtherReasons: stillPaused)
        if !hasActiveGlobalPauseReason {
            let weBridge = WallpaperEngineXBridge.shared
            if weBridge.isControllingExternalEngine {
                for sid in toResume.subtracting(stillPaused)
                    where weBridge.isManaging(screenID: sid) {
                    weBridge.resumeWallpaper(for: sid)
                }
            }
        }
    }


}

private struct WindowSnapshot: @unchecked Sendable {
    struct Window: @unchecked Sendable {
        let pid: pid_t
        let layer: Int
        let alpha: Double
        let bounds: CGRect

        func isVisibleContentWindow(excluding excludedProcessIDs: Set<pid_t>) -> Bool {
            WallpaperAutoPauseApplicationIdentity.isForeignContentWindow(
                ownerPID: pid, layer: layer, alpha: alpha, excluding: excludedProcessIDs
            )
        }
    }

    let screenFrames: [String: CGRect]
    let windows: [Window]
    let excludedProcessIDs: Set<pid_t>
    let effectOverlayProcessIDs: Set<pid_t>
}
