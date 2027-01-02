import Foundation
import Darwin
import AppKit
import AVFoundation
import CryptoKit
import CoreGraphics
import ColorSync
import QuartzCore
import CoreAudio
import Vision
import ImageIO

enum FrameInterpolationTargetFPSResolver {
    static let defaultsKey = "frame_interpolation_target_fps"
    static let allowedFixedFPSValues: [Int] = [30, 60, 90, 120]

    static var storedRawValue: Double {
        WaifuXPreferences.shared.object(forKey: defaultsKey) as? Double ?? 60
    }

    static func targetFPS(for screen: NSScreen?) -> Int {
        nearestAllowedFixedFPS(Int(storedRawValue.rounded()))
    }

    static func targetFPSForManualAction() -> Int {
        return targetFPS(for: NSScreen.main ?? NSScreen.screens.first)
    }

    static func nearestAllowedFixedFPS(_ fps: Int) -> Int {
        allowedFixedFPSValues.min { lhs, rhs in
            abs(lhs - fps) < abs(rhs - fps)
        } ?? 60
    }
}

/// 播放进度记忆的纯规则；不依赖 AVPlayer，可由独立测试从本文件提取运行。
enum VideoPlaybackResumePolicy {
    static func validPosition(_ seconds: Double?) -> Double? {
        guard let seconds, seconds.isFinite, seconds > 1 else { return nil }
        return seconds
    }

    /// 循环末端前 1 秒不再作为续播点，避免启动先闪片尾再循环。
    static func isNearEnd(_ position: Double, duration: Double?) -> Bool {
        guard let duration, duration.isFinite, duration > 2 else { return false }
        return position >= max(1, duration - 1)
    }

    static func clampedPosition(_ position: Double, duration: Double?) -> Double {
        guard let valid = validPosition(position) else { return 0 }
        guard let duration, duration.isFinite, duration > 2 else { return valid }
        return isNearEnd(valid, duration: duration) ? 0 : min(valid, duration - 1)
    }

    static func isPlaybackActive(onEndModeScreens: Set<String>, screenIDs: [String]) -> Bool {
        !screenIDs.isEmpty && screenIDs.allSatisfy { !onEndModeScreens.contains($0) }
    }

    static func pruning(
        _ positions: [String: Double],
        activePaths: Set<String>,
        limit: Int = 64
    ) -> [String: Double] {
        guard positions.count > max(0, limit) else { return positions }
        return positions.filter { activePaths.contains($0.key) }
    }
}

/// 宿主只持有观测结果，扩展拥有 state 文件；无 PID 的旧协议不能用文件年龄推断死亡。
/// 纯规则留在本文件，回归可提取执行，不启动 AppKit / AVPlayer。
enum WallpaperExtensionHostStatePolicy {
    static func isActive(reportedActive: Bool, ownerDefinitelyDead: Bool) -> Bool {
        reportedActive && !ownerDefinitelyDead
    }

    static func legacyRecovery(
        previous: UInt64, observedInactive: Bool, reportsDesiredSources: Bool
    ) -> UInt64 {
        observedInactive && !reportsDesiredSources ? previous &+ 1 : previous
    }

    static func ownsCompletion(
        generation: UInt64, inFlightGeneration: UInt64?
    ) -> Bool {
        inFlightGeneration == generation
    }

    struct VideoSource: Hashable {
        let displayID: UInt32
        let path: String
        let fileSize: UInt64
        let modifiedAt: TimeInterval
        let fileNumber: UInt64
    }

    struct SyncSignature: Equatable {
        let owner: String
        let legacyRecovery: UInt64
        let sources: Set<VideoSource>
    }

    static func shouldSync(
        _ signature: SyncSignature,
        completed: SyncSignature?,
        inFlight: SyncSignature?
    ) -> Bool {
        // A 已完成、B 正在排队、用户又选 A：必须作废 B 并重新提交 A（不能只比 completed）。
        signature != inFlight && (inFlight != nil || signature != completed)
    }
}

enum VideoWallpaperDisplayRecoveryPolicy {
    static func shouldRebuildNativePipeline(
        afterDisplayWake: Bool,
        displayConfigurationChanged: Bool,
        externalRenderingActive: Bool
    ) -> Bool {
        !externalRenderingActive && (afterDisplayWake || displayConfigurationChanged)
    }

    /// 外置独立视频进程收到屏幕参数通知（如应用切换导致 Dock/visibleFrame 微调）时，
    /// 只有进程未运行、显示器拓扑/分辨率/缩放真正变化、或目标屏尚未挂载才允许重配，
    /// 避免无谓重发 `.set` 拆掉正在播放的管线引发桌面闪跳。
    static func shouldReconfigureExternalRenderer<Signature: Equatable>(
        displayConfigurationChanged: Bool,
        rendererIsRunning: Bool,
        currentTargetConfigurations: [Signature],
        lastAppliedConfigurations: [Signature],
        targetScreenIDs: Set<String>,
        liveVideoScreenIDs: Set<String>
    ) -> Bool {
        if !rendererIsRunning {
            return true
        }
        if displayConfigurationChanged {
            return true
        }
        if currentTargetConfigurations != lastAppliedConfigurations {
            return true
        }
        if !targetScreenIDs.isSubset(of: liveVideoScreenIDs) {
            return true
        }
        return false
    }
}

@MainActor
final class VideoWallpaperManager: ObservableObject {
    static let shared = VideoWallpaperManager()
    static let externalVideoRendererDefaultsKey = "external_video_renderer_enabled"

    // MARK: - 子进程渲染开关（P1：验证 Screen Time 隔离）
    //
    // 开启时，视频壁纸渲染走独立子进程 wallpaper-video-renderer，
    // 主进程不再持有可见窗口，从而不被 Screen Time 计入使用时长。
    // 关闭时，走原有的主进程内渲染路径（VideoWallpaperManager.createWindow 等）。
    // 默认使用主进程内置播放器；用户可在设置中切换到独立子进程。
    private(set) var useExternalVideoRenderer: Bool =
        WaifuXPreferences.shared.object(forKey: externalVideoRendererDefaultsKey) as? Bool ?? false

    /// 子进程控制器（仅 useExternalVideoRenderer=true 时使用）
    private let externalRenderer = VideoRendererProcessController.shared

    /// 是否正在通过子进程渲染（用于区分"无壁纸"与"子进程渲染中"）
    private var externalRenderingActive = false {
        didSet { if oldValue != externalRenderingActive { desktopPresentationChanged() } }
    }
    /// 只读诊断访问器（状态栏路由打点用）
    var externalRenderingActiveForDiagnostics: Bool { externalRenderingActive }
    /// External renderer 的暂停状态不依赖主进程 AVPlayer。
    private var externalPausedScreenIDs = Set<String>()
    /// 首帧事件对应的物理屏幕 ID。external renderer 的 `set` 返回 OK
    /// 只代表播放器/窗口已创建，跨类型交接必须等这里确认后才能拆旧内容。
    private var externalFirstFrameReadyScreenIDs = Set<String>()
    /// 每屏当前有效的 renderer 请求。迟到的旧首帧/结束事件必须被丢弃。
    private var externalRequestIDByScreenID: [String: String] = [:]
    /// 已至少提交过一帧的 external 视频屏。正在后方预热的新窗口不能被当作旧内容置顶。
    private var externalPresentedScreenIDs = Set<String>() {
        didSet { if oldValue != externalPresentedScreenIDs { desktopPresentationChanged() } }
    }
    /// 子进程已为该屏建过桌面窗。视频→视频交接只看这个集合，不要求首帧已到。
    private var externalOwnedScreenIDs = Set<String>()
    /// 该屏已经有可保的旧视频画面：要么首帧已提交，要么子进程窗还在。
    private var externalLiveVideoScreenIDs: Set<String> {
        externalPresentedScreenIDs.union(externalOwnedScreenIDs)
    }
    private var externalCropRevisionByScreenID: [String: UInt64] = [:]
    /// 屏幕仍在等待主进程提交跨类型/视频交叉淡入；提交前不能触发菜单栏条带暴露。
    private var externalPendingCommitScreenIDs = Set<String>()
    /// 共享解码首帧超时后已降级为独立解码重试过的屏。每次 apply 重置，防死循环。
    private var externalFallbackAttemptedScreenIDs = Set<String>()
    /// 取消过期的 Scene/Web -> video 交接任务。
    private var externalTransitionGeneration: UInt64 = 0
    private var externalRendererRestartAttempt = 0
    private var externalRendererRestartWorkItem: DispatchWorkItem?
    /// 无值守重启熔断上限：连续失败达到该次数后放弃自动重启。
    /// 只有 daemon 成功 ready、用户显式停止/切换壁纸（cancelExternalRendererRestart）
    /// 或 forceRecycle 才会复位计数，因此不影响正常使用。
    private static let externalRendererRestartMaxAttempts = 8
    /// IPC 改为 async 后，连续的 set / 显示器重连可能在等待 socket 回包时交错，
    /// 从而覆盖彼此的 per-screen 映射。只串行实际修改 renderer 状态的短事务；
    /// 首帧交接仍由独立任务等待，不持有这个门。
    private var externalRendererTransactionActive = false
    private var externalRendererTransactionWaiters: [CheckedContinuation<Void, Never>] = []
    /// 事务代际：watchdog 强制释放或卡死持有者晚到释放时递增，防止误放新事务。
    private var externalRendererTransactionEpoch: UInt64 = 0

    /// 切换视频渲染后端，并重建当前视频壁纸。
    /// 设置变化发生在运行中时，先保存每屏视频映射，再停掉旧路径，最后逐屏恢复。
    func setExternalVideoRendererEnabled(_ enabled: Bool) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.setExternal", ["enabled": enabled]); return }

        guard useExternalVideoRenderer != enabled else { return }

        useExternalVideoRenderer = enabled
        WaifuXPreferences.shared.set(enabled, forKey: Self.externalVideoRendererDefaultsKey)

        guard hasActiveVideoWallpaper else {
            if !enabled, externalRenderer.isRunning {
                externalRenderer.stopDaemon()
            }
            externalRenderingActive = false
            return
        }

        let targetScreens = screensForVideoWallpaperTargets()
        let snapshots = targetScreens.compactMap { screen -> (
            screen: NSScreen,
            videoURL: URL,
            posterURL: URL?,
            muted: Bool
        )? in
            guard let videoURL = videoURL(for: screen),
                  FileManager.default.fileExists(atPath: videoURL.path) else {
                return nil
            }
            return (
                screen: screen,
                videoURL: videoURL,
                posterURL: posterURL(for: screen),
                muted: isMuted
            )
        }
        let wasPaused = isPaused

        // stopWallpaper clears the old renderer state and leaves the selected
        // source files available in this local snapshot for reapplication.
        stopWallpaper()

        Task { @MainActor [weak self] in
            guard let self else { return }
            for snapshot in snapshots {
                do {
                    try await self.applyVideoWallpaper(
                        from: snapshot.videoURL,
                        posterURL: snapshot.posterURL,
                        muted: snapshot.muted,
                        targetScreen: snapshot.screen,
                        animatedTransition: false,
                        usesSharedVideoDecoder: false,
                        forceRebuild: true
                    )
                } catch {
                    AppLogger.error(.wallpaper, "切换视频渲染后端时恢复壁纸失败", metadata: [
                        "screen": snapshot.screen.localizedName,
                        "video": snapshot.videoURL.lastPathComponent,
                        "enabled": enabled,
                        "error": error.localizedDescription
                    ])
                }
            }
            if wasPaused, self.hasActiveVideoWallpaper {
                self.pauseWallpaper()
            }
        }
    }

    /// 记录最近一次成功挂载视频壁纸时的目标显示器配置。
    /// 某些窗口激活/隐藏路径会误触发 `didChangeScreenParametersNotification`，
    /// 但桌面显示器的实际 frame / scale 并没有变化；这类通知不应重建播放器。
    private struct ScreenConfigurationSignature: Hashable {
        let screenID: String
        let originX: Int
        let originY: Int
        let width: Int
        let height: Int
        let scale: Int

        init(screen: NSScreen) {
            let frame = screen.frame
            self.screenID = screen.wallpaperScreenIdentifier
            self.originX = Self.quantize(frame.origin.x)
            self.originY = Self.quantize(frame.origin.y)
            self.width = Self.quantize(frame.width)
            self.height = Self.quantize(frame.height)
            self.scale = Self.quantize(screen.backingScaleFactor)
        }

        private static func quantize(_ value: CGFloat) -> Int {
            Int((value * 1000).rounded())
        }
    }

    @Published private(set) var currentVideoURL: URL?
    /// 是否有任何屏幕正在播放视频壁纸（外部使用）
    var isVideoWallpaperActive: Bool {
        return !videoURLByScreen.isEmpty || !videoURLByScreenFingerprint.isEmpty
    }
    /// 已废弃：多屏场景下请使用 `posterURL(for:)` 获取指定屏幕的 poster
    @Published private(set) var currentPosterURL: URL?
    @Published private(set) var isMuted = true
    @Published private(set) var isPaused = false
    /// 仅状态栏「暂停动态壁纸」会置位。前台遮挡/全屏/电池等自动暂停不得写入此标记，
    /// 否则长期遮挡后的 persist/restore 会把自动暂停当成用户暂停，再也无法自动恢复。
    private var userRequestedPause = false
    /// 主进程视频的按屏暂停状态。不能只依赖 AVPlayer.rate：合帧、重建和
    /// AVPlayerLooper 的 ready 回调都会在 rate == 0 时尝试恢复播放，导致
    /// 手动暂停或自动暂停很快失效。
    private var nativePausedScreenIDs = Set<String>()
    private var nativePausedScreenFingerprints = Set<String>()

    // MARK: - 唤醒及桌面切换后的播放推进校验
    //
    // 唤醒重建窗口 ≠ 画面恢复推进：AVPlayer 在系统休眠后常见 rate=1 但
    // currentTime 不再前进（解码器/音频会话被系统压制）。此时 Release 日志里
    // 只剩「窗口已重建」，用户看到的却是静止画面——2026-10-20 用户日志就是
    // 这个形态（内建屏视频窗 6 秒后重建，没有任何播放状态证据，最终靠退出
    // 重开 App 恢复）。这里在唤醒恢复后做一次时间轴采样，对独占解码管线且
    // 确实停滞的屏重建一次管线，并把结论写成 error 级日志（Release 可见）。
    private static let wakePlaybackWatchdogDelay: TimeInterval = 2.5
    private static let wakePlaybackSampleWindow: TimeInterval = 0.8
    private static let wakePlaybackMinimumAdvance: Double = 0.02
    private var wakePlaybackWatchdogTask: Task<Void, Never>?
    private var wakePlaybackWatchdogGeneration: UInt64 = 0
    /// 应用切换也会触发校验，不能让切换焦点或重建时的 rate 通知反复拆窗。
    private var stallRebuildCooldownUntil: [String: TimeInterval] = [:]
    /// 唤醒后锁屏标记残留的对账任务（合盖唤醒常丢失 screenIsUnlocked 通知）。
    private var staleScreenLockReconcileTask: Task<Void, Never>?
    @Published private(set) var volume: Double = 1.0
    /// 最近一次进入菜单的主视频速度。实际保存和应用均按视频路径进行。
    @Published private(set) var playbackRate: Double = 1.0
    private var playbackRateByPath: [String: Double] = [:]
    /// 壁纸变更计数器（每次 applyVideoWallpaper 成功切换后自增）。
    /// 外部订阅此属性可感知任意壁纸切换事件，不受 `currentVideoURL` 值是否变化影响。
    @Published private(set) var wallpaperChangeCount: UInt64 = 0

    /// 每个屏幕的独立 poster（key 为 screenID），解决多屏自动更换时 poster 被覆盖的问题
    private var posterURLByScreen: [String: URL] = [:]
    /// 同一 poster 的物理显示器指纹索引，用于外接屏重连后 screenID 变化时恢复。
    private var posterURLByScreenFingerprint: [String: URL] = [:]
    /// 每个屏幕独立的视频文件路径；解决多屏分别设置不同视频后重启只能恢复最后一块屏的问题。
    private var videoURLByScreen: [String: URL] = [:]
    /// 每个物理显示器对应的视频文件路径，用于 screenID 变化后的恢复。
    private var videoURLByScreenFingerprint: [String: URL] = [:]
    private struct PendingDisplayVideoSwitch {
        let videoURL: URL
        let posterURL: URL?
        let muted: Bool
        let screenID: String
        let fingerprint: String
        let screenName: String
        let requestedAt: Date
    }
    /// 多屏自动切换串行门控：一块屏稳定前，其它屏的切换先缓存，避免三路 AVPlayer/海报写入一起抢资源。
    private var activeDisplaySwitchScreenID: String?
    private var pendingDisplaySwitches: [String: PendingDisplayVideoSwitch] = [:]
    private var displaySwitchReleaseWorkItem: DispatchWorkItem?
    /// 每个屏幕独立的 poster 设置任务，避免一块屏的新任务取消掉另一块屏的恢复。
    private var posterTasks: [String: Task<Void, Never>] = [:]
    /// 每个屏幕当前有效的 poster 加载令牌，防止旧封面在异步加载完成后盖回新播放器。
    private var posterDisplayTokens: [String: UUID] = [:]
    /// 本地 poster 同步缓存（fileURL path → image），播完即换时必须立刻盖住结束帧，不能等 URLSession。
    private var posterImageCache: [String: NSImage] = [:]
    private var posterCacheBudget = VideoPosterCacheBudget()
    /// 每个屏幕的独立音量（key 为 screenID），未设置时回退到全局 `volume`
    private var volumeByScreen: [String: Double] = [:]
    /// 音量的物理显示器指纹索引，用于 screenID 变化后的恢复。
    private var volumeByScreenFingerprint: [String: Double] = [:]

    private var windows: [String: WallpaperVideoWindow] = [:]
    /// 沉浸模式激活标记：新建视频窗与过渡快照窗沿用沉浸顶层层级。
    private var isImmersionModeActive: Bool = false

    func hasActiveVideoWindow(for screenID: String) -> Bool {
        windows[screenID] != nil
    }

    func setImmersionMode(_ enabled: Bool) {
        isImmersionModeActive = enabled
        let targetLevel: NSWindow.Level = enabled
            ? ImmersionModeManager.wallpaperWindowLevel
            : .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        for window in windows.values {
            window.level = targetLevel
            window.orderFrontRegardless()
        }
    }
    /// 窗口创建时的物理屏指纹。screenID（CGDirectDisplayID）睡眠/重插后会重新编号，
    /// 该映射让 existingVideoWindowEntry / 异键窗口收敛能按指纹找回旧键窗口。
    private var windowFingerprintByScreenID: [String: String] = [:]
    private var players: [String: AVQueuePlayer] = [:]
    private var loopers: [String: AVPlayerLooper] = [:]
    /// Explicit global multi-display sync: one AVQueuePlayer for all target screens.
    /// Opportunistic same-file sharing across a subset of screens also reuses player
    /// instances via `findReusablePlayerComponents` without requiring this flag.
    private var usesSharedVideoDecoder = false
    private var sharedVideoPlayer: AVQueuePlayer?
    private var sharedVideoLooper: AVPlayerLooper?
    private var sharedVideoItem: AVPlayerItem?
    /// 解码管线的不可变文件锚点。不能用 `currentVideoURL` 判断 player 归属：
    /// 单屏切换会在新 player 创建前更新全局 URL，从而把旧共享管线误认成新文件。
    /// 一个 player 从创建到释放始终锚定同一个物理文件；屏幕引用由 `players` 映射管理。
    private var anchoredVideoPathByPlayerID: [ObjectIdentifier: String] = [:]
    /// AVPlayerLooper 可能在下一个 run loop 才把 template item 复制进队列。
    /// 保留每条管线的源 item，让另一块同时创建的屏幕即使在
    /// `currentItem == nil` 的窗口期也能立即复用这条解码管线。
    private var sourceVideoItemByPlayerID: [ObjectIdentifier: AVPlayerItem] = [:]
    /// 同一文件同时创建多屏时，其它屏幕不立即挂到尚未起播的
    /// 共享 player。等领头屏首帧后已经连续播放，再逐屏附加。
    private var pendingSharedFollowerScreenIDsByPlayerID: [ObjectIdentifier: Set<String>] = [:]
    private var sharedFollowerAttachmentTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// 全局同源视频切换采用双代管线：旧共享 player 保持可见，新共享 player
    /// 在每屏隐藏 layer 中预热；所有 layer 都有首帧后再统一交叉淡入。
    private var globalTransitionGeneration: UInt64 = 0
    private var globalTransitionObservers: [NSKeyValueObservation] = []
    private var globalTransitionTimeout: DispatchWorkItem?
    private var globalTransitionReadyScreenIDs = Set<String>()
    private var globalTransitionDidBeginCommit = false
    private var globalTransitionPendingCompletionScreenIDs = Set<String>()
    private var pendingGlobalTransitionPlayer: AVQueuePlayer?
    private var pendingGlobalTransitionLooper: AVPlayerLooper?
    private var globalTransitionResourceCleanup: SingleUseAction?
    /// 单屏异步交接期间，旧 player 已从 `players` 映射摘除但仍是主层可见画面。
    /// 显式保活，防止 rebuild 末尾的 orphan 清扫提前把旧画面断开。
    private var transitionRetainedPlayers: [ObjectIdentifier: AVQueuePlayer] = [:]
    private var transitionRetainedPlayerOwners: [ObjectIdentifier: Set<String>] = [:]
    private var transitionRetentionTokens: [ObjectIdentifier: [String: UUID]] = [:]
    private struct ScreenTransitionSourceRollback {
        let videoURL: URL
        let posterURL: URL?
        let fingerprint: String
    }
    private var screenTransitionSourceRollbacks: [String: ScreenTransitionSourceRollback] = [:]
    /// Scene/Web/独立静态图 → 视频：旧内容保留到新 AVPlayerLayer 首帧可显示。
    private var pendingCrossTypeVideoScreenIDs = Set<String>()
    /// 只有已经完成首帧提交的窗口才是“可保留的旧视频”。正在后方预热的窗口
    /// 不能被下一次 Scene/Web 切换提到前台，否则其黑色 freeze layer 会形成长黑场。
    private var presentedVideoScreenIDs = Set<String>() {
        didSet { if oldValue != presentedVideoScreenIDs { desktopPresentationChanged() } }
    }

    private func desktopPresentationChanged() {
        guard BackgroundRuntimeRole.isHelper, !BackgroundRuntimeRole.isIsolatedTest else { return }
        LockScreenWallpaperService.shared.scheduleDesktopOwnershipUpdate()
    }

    func hasPresentedDesktopVideo(on screen: NSScreen) -> Bool {
        let id = screen.wallpaperScreenIdentifier
        if externalRenderingActive { return externalPresentedScreenIDs.contains(id) }
        return presentedVideoScreenIDs.contains(id) && windows[id] != nil
    }
    private struct GlobalTransitionSourceRollback {
        let currentVideoURL: URL?
        let currentPosterURL: URL?
        let videoURLByScreen: [String: URL]
        let videoURLByScreenFingerprint: [String: URL]
        let posterURLByScreen: [String: URL]
        let posterURLByScreenFingerprint: [String: URL]
    }
    private var globalTransitionSourceRollback: GlobalTransitionSourceRollback?
    private struct ExternalTransitionSourceRollback {
        let currentVideoURL: URL?
        let currentPosterURL: URL?
        let isMuted: Bool
        let isPaused: Bool
        let usesSharedVideoDecoder: Bool
        let externalRenderingActive: Bool
        let videoURLByScreen: [String: URL]
        let videoURLByScreenFingerprint: [String: URL]
        let posterURLByScreen: [String: URL]
        let posterURLByScreenFingerprint: [String: URL]
        let videoTargetScreenIDs: Set<String>
        let videoTargetScreenFingerprints: Set<String>
        let externalPausedScreenIDs: Set<String>
        let externalRequestIDByScreenID: [String: String]
        let externalPresentedScreenIDs: Set<String>
        let externalOwnedScreenIDs: Set<String>
        let externalFirstFrameReadyScreenIDs: Set<String>
        let externalPendingCommitScreenIDs: Set<String>
        let externalCropRevisionByScreenID: [String: UInt64]
        let videoSizes: [String: CGSize]
        let videoLetterboxContentCrops: [String: VideoLetterboxCrop]
        let frameInterpolationDecisionsByScreen: [String: VideoFrameInterpolationDecision]
        let frameInterpolatedPlaybackURLByScreen: [String: URL]
    }
    /// 每屏视频真实像素尺寸缓存（naturalSize + preferredTransform），供 crop 计算用。设置壁纸时填充。
    private var videoSizes: [String: CGSize] = [:]
    /// 每屏视频源文件自带黑边的内容裁切框。只在全屏自动铺满模式下叠加。
    private var videoLetterboxContentCrops: [String: VideoLetterboxCrop] = [:]
    private var videoLetterboxAnalysisTasks: [String: Task<VideoLetterboxCrop?, Never>] = [:]
    private var videoLetterboxAnalysisRevisionByScreen: [String: String] = [:]
    private var videoLetterboxCropCache: [String: VideoLetterboxCrop] = [:]
    private var videoLetterboxNoCropCache = Set<String>()
    /// 每屏原生视频补帧判断结果。补帧完成后会直接替换源视频文件。
    private var frameInterpolationDecisionsByScreen: [String: VideoFrameInterpolationDecision] = [:]
    private var frameInterpolationAnalysisTasks: [String: Task<VideoFrameInterpolationDecision, Never>] = [:]
    private var frameInterpolatedPlaybackURLByScreen: [String: URL] = [:]
    /// 延迟释放的工作项，用于取消上一次未执行的清理，避免快速切换时多组 AVPlayer 并发驻留
    private let pendingPlayerCleanups = DeferredResourceCleanup()
    private let pendingWindowCleanups = DeferredResourceCleanup()
    /// 播放器泄漏审计：弱引用登记每条管线，定期对照活跃集合。
    /// 线上实测：换壁纸时散落的强引用（transitionRetainedPlayers / KVO token /
    /// fadeInTimeouts 工作项等）任一漏清理都会让旧管线永生——用户机 14.7 小时
    /// 堆积 84 条打开的视频文件 ≈ 9.5GB。审计负责兜底：
    /// 1) 转场保留超过 transitionRetentionMaxAge → 强制解除（正常只需几秒）；
    /// 2) 不在任何活跃集合超过 playerLeakStaleGrace → 清 items 摘层，
    ///    释放解码缓冲与文件句柄（对象即使仍被未知引用钉住，大头内存也会归零）。
    /// 清 items 与摘层分两步，规避 MediaToolbox 后台异步清理窗口的 SIGSEGV
    ///（同 teardownAll 注释的延迟释放策略）。
    private struct LeakAuditEntry {
        weak var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
        var createdAt: Date
        var hammerAttempted: Bool
    }
    private var playerLeakAuditEntries: [ObjectIdentifier: LeakAuditEntry] = [:]
    private var leakedPipelineCount = 0
    private var playerLeakAuditTimer: DispatchSourceTimer?
    /// 转场保留的开始时间：正常几秒内解除，超龄即视为被交叠切换作废。
    private var transitionRetentionStartedAt: [ObjectIdentifier: Date] = [:]
    private let playerLeakAuditInterval: TimeInterval = 10.0
    private let playerLeakStaleGrace: TimeInterval = 30.0
    private let transitionRetentionMaxAge: TimeInterval = 20.0
    /// 启动时等待视频首帧就绪的 KVO 观察器（key: screenID）
    private var playerItemObservers: [String: NSKeyValueObservation] = [:]
    /// KVO 回调对应的稳定令牌，避免旧回调清理掉新的淡入流程。
    private var playerItemObserverTokens: [String: UUID] = [:]
    /// 启动淡入超时工作项（key: screenID）
    private var fadeInTimeouts: [String: DispatchWorkItem] = [:]

    /// "播完即换"模式下的播放器播放结束观察者（key: screenID）
    private var playbackEndObservers: [String: Any] = [:]

    /// macOS 26+：扩展是否报告活跃 context（桌面或锁屏均可能存在）。
    /// 这里只是宿主观测，不表示当前锁屏，也不改变桌面本地播放器生命周期。
    /// 非 macOS 26 系统始终为 false。
    private(set) var isLockScreenExtensionActive = false

    /// 锁屏镜像是否实际可用（结合文件状态和 Socket 管线活跃度）。
    /// `isLockScreenExtensionActive` 由扩展写入的 state JSON 驱动，
    /// 但该文件可能因时序未及时写出；额外检查 `hasActivePipeline` 确保不遗漏已注册 surface 的活跃实例。
    /// 同时受 `dynamic_lock_screen_enabled` 开关控制 — 关闭时返回 false。
    ///
    /// 此属性只授权锁屏期间的菜单路由；解锁态即使存在健康桌面 context 也返回 false。
    /// 如需判断用户是否已启用动态锁屏功能（持久化设置），请使用 `isLockScreenEnabled`。
    var isLockScreenMirroringActive: Bool {
        if BackgroundRuntimeRole.isRemoteUI { return false }
        if #available(macOS 26.0, *) {
            // 用户在设置中关闭了动态锁屏 → 视作未激活
            guard WaifuXPreferences.shared.object(forKey: "dynamic_lock_screen_enabled") as? Bool ?? true else {
                return false
            }
            // 控制资格与 context 生命周期分开：桌面也可有存活的扩展实例。
            // 仅在真实锁屏期间允许菜单控制走扩展 prefs，不能据此回写扩展 state。
            guard isScreenLocked else { return false }
            // 先检查内存标志（避免不必要的文件 I/O）
            guard isLockScreenExtensionActive || WallpaperExtensionSocketServer.shared.hasActivePipeline else {
                // 内存标志为 false 时主动回退读 state 文件，
                // 防止 clearExtensionState 后未收到通知导致标志过期
                checkExtensionState()
                guard isLockScreenExtensionActive || WallpaperExtensionSocketServer.shared.hasActivePipeline else {
                    return false
                }
                return true
            }
            return true
        }
        return false
    }

    /// 用户是否已启用动态锁屏功能（持久化 UserDefaults 设置，与扩展当前是否运行无关）。
    /// 用于在切换桌面壁纸时保护锁屏实例状态不被清除。
    /// - 返回 true：用户已在设置中开启动态锁屏 → 不清除锁屏镜像帧源缓存
    /// - 返回 false：用户已关闭或从未配置 → 正常清理
    var isLockScreenEnabled: Bool {
        if #available(macOS 26.0, *) {
            return WaifuXPreferences.shared.object(forKey: "dynamic_lock_screen_enabled") as? Bool ?? false
        }
        return false
    }

    /// 系统壁纸同步是否启用（默认开启）。关闭后冻结 setDesktopImageURL 链路，
    /// App 不再写入系统桌面/锁屏静态壁纸；mp4/场景/web 动态壁纸引擎不受影响。
    var isSystemWallpaperSyncEnabled: Bool {
        WaifuXPreferences.shared.object(forKey: "system_wallpaper_sync_enabled") as? Bool ?? true
    }

    /// The toggle prepares extension sources; it does not select the extension
    /// in System Settings. Preserve selected/unknown choices, but let ordinary
    /// system wallpaper follow when the store confirms WaifuX is not selected.
    var shouldPreserveLockScreenWallpaperSelection: Bool {
        guard isLockScreenEnabled else { return false }
        guard !BackgroundRuntimeRole.isIsolatedTest else { return true }
        var displayUUIDs = Set<String>()
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return true }
            displayUUIDs.insert(CFUUIDCreateString(nil, uuid) as String)
        }
        return WallpaperStoreSelectionProbe.currentSelection(displayUUIDs: displayUUIDs) != .notSelected
    }

    /// 同步给 web daemon（wallpaperengine-cli）的热更新控制文件路径。
    /// daemon 长驻进程读此文件，避免仅依赖启动时 env。
    static let systemWallpaperSyncControlPath = "/tmp/waifux-system-wallpaper-sync.json"

    /// 把当前「系统壁纸同步」状态写到控制文件，供 web daemon 即时遵守。
    func publishSystemWallpaperSyncControlToWebDaemon() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.publishSync", [:]); return }
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }

        let enabled = isSystemWallpaperSyncEnabled
        let payload: [String: Any] = [
            "enabled": enabled,
            "updatedAt": Date().timeIntervalSince1970,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else { return }
        try? data.write(to: URL(fileURLWithPath: Self.systemWallpaperSyncControlPath), options: .atomic)
        print("[VideoWallpaperManager] 🧊 已发布系统壁纸同步状态到 web daemon: enabled=\(enabled)")
    }

    private var autoRemoveVideoLetterboxEnabled: Bool {
        WaifuXPreferences.shared.object(forKey: "auto_remove_video_letterbox") as? Bool ?? false
    }

    private func frameInterpolationTargetFPS(for screen: NSScreen?) -> Int {
        FrameInterpolationTargetFPSResolver.targetFPS(for: screen)
    }

    /// 已选择扩展时，静态 poster 写入会覆盖该选择；扩展暂未运行也必须保护。
    /// 仅开启开关但确认未选择扩展时，仍允许系统墙纸同步。
    private var shouldSkipStaticPosterForDynamicLockScreen: Bool {
        shouldPreserveLockScreenWallpaperSelection
    }

    /// 应挂载 MP4 壁纸层的屏幕 ID（`NSScreen.wallpaperScreenIdentifier`）。唤醒 / 分辨率变化时全局 `rebuildWindows()` 只重建这些屏，避免「只设一块屏动态」却给所有显示器都建了视频窗。
    private var videoTargetScreenIDs = Set<String>()
    /// 应挂载 MP4 壁纸层的物理显示器指纹。不要在显示器断开时清理，重连后靠它找回目标屏。
    private var videoTargetScreenFingerprints = Set<String>()

    /// 标记哪些屏幕使用"播完即换"模式（key: screenID）
    private var onEndModeScreens = Set<String>()

    /// 不同作品常共用 preview.jpg 这个文件名，必须按来源隔离副本。
    private var posterSlots: [String: Int] = [:]

    private let defaults = WaifuXPreferences.shared
    private let stateKey = "video_wallpaper_state_v1"
    private let playbackRateByPathKey = "video_wallpaper_playback_rate_by_path_v1"
    /// 各视频文件的有效播放位置；Helper 重启恢复时定位，避免「启动即从头重放」。
    /// 与 stateKey 同存于 WaifuXPreferences.shared。
    private let resumePositionsKey = "video_wallpaper_resume_positions_v1"
    private var resumePositions: [String: Double] = [:]
    private var resumePositionsLoaded = false
    private var resumePositionTimer: Timer?
    private struct PendingPlaybackResume {
        let token: UUID
        let path: String
        var task: Task<Void, Never>?
    }
    private var pendingPlaybackResumes: [ObjectIdentifier: PendingPlaybackResume] = [:]
    static let minPlaybackRate: Double = 0.5
    static let maxPlaybackRate: Double = 2.0
    private let originalWallpaperKey = "video_wallpaper_original_desktop_v2"  // 旧版原始壁纸快照 key，仅用于清理遗留数据
    private let delayedCleanupRetention: TimeInterval = 0.5
    private let localVideoForwardBufferDuration: TimeInterval = 5.0
    private let largeLocalVideoForwardBufferDuration: TimeInterval = 2.0
    /// 外置盘视频缓冲：慢速外置盘 IO 带宽有限，需要更大的前向缓冲防止 stall。
    private let externalVolumeVideoForwardBufferDuration: TimeInterval = 12.0
    /// 外置盘大文件（>1GB）缓冲：在大缓冲基础上再上调，应对 4K 120Hz 高码率。
    private let externalVolumeLargeVideoForwardBufferDuration: TimeInterval = 20.0
    /// 机会式共享解码的最大屏幕数上限。
    /// 超过此数时为新屏创建独立 player，避免单 player 驱动多块高刷屏时 VSync 对齐压力导致卡顿。
    /// 显式全局同步（usesSharedVideoDecoder）路径不受此限制，尊重用户主动选择。
    private let maxOpportunisticShareScreenCount = 2
    /// 视频→视频同窗交叉淡入时长（新层首帧真正推进后才开始）。
    private let automaticSwitchTransitionDuration: TimeInterval = 0.45
    /// 交叉淡入期间窗口保持非不透明（与 Web 同一契约），桌面层不被挂起，
    /// 菜单栏 backdrop 能在 poster 落桌面后懒采样（~10s 节拍）；读回确认后再保持这么久才转不透明。
    private let videoSamplingHoldAfterDesktopWrite: UInt64 = 15_000_000_000
    /// 采样期窗口 alpha：肉眼与 1 无差别，但不会触发「不透明覆盖 → 挂起壁纸层」。
    private static let videoSamplingWindowAlpha: CGFloat = 0.99999
    /// 每屏采样保持令牌；新一次 apply 或过时任务据此放弃转不透明。
    private var videoSamplingHoldTokens: [String: UUID] = [:]
    private var lateSamplingPosterTasks: [String: Task<Void, Never>] = [:]
    private var lateSamplingPosterTokens: [String: UUID] = [:]
    private var videoSamplingOwnershipByScreen: [String: WallpaperCrossTypeTransitionCoordinator.RequestToken] = [:]
    private let automaticSwitchReadyTimeout: TimeInterval = 1.2
    /// 自动切换时 poster 写入系统桌面的短延迟。
    /// 视频窗已覆盖桌面，无需等 2s；过长会让「动态壁纸静帧」体感极慢。
    /// 仅保留极短 settle，避免切换瞬间 setDesktopImage 与窗口重建抢同一时刻。
    private let deferredPosterSyncDelay: TimeInterval = 0.35
    private let displaySwitchStableDelay: TimeInterval = 1.0
    private let displaySwitchTimeout: TimeInterval = 8.0

    /// 桌面层 NSWindow / CALayer 隐式动画在 App 非活跃时经常不推进，
    /// 表现就是「自动切换已经 apply 了，但画面要点一下 / 锁屏 / 开设置才更新」。
    /// 前台可做淡入；后台/未激活时必须瞬时提交。
    private static var shouldAnimateDesktopPresentation: Bool {
        NSApp.isActive && NSApp.isRunning
    }

    /// 立刻把桌面壁纸窗提到可见态（无 animator），并强制 flush 合成。
    private static func revealDesktopWallpaperWindow(_ window: NSWindow) {
        // 幂等：只有「还没显示出来」的窗口（硬切新建窗 alpha=0）才做不透明 + 淡入。
        // 已可见的窗口（同窗交叉淡入刚结束 / 菜单栏 forceCommit 重复提交 / 采样保持期）
        // 不能再把 alpha 打回 0，否则会整窗再闪一次，也会提前结束采样保持。
        let needsFadeIn = !window.isVisible || window.alphaValue < 0.01
        if needsFadeIn {
            // 不透明窗口 + 短淡入：桌面已写好静态帧并完成菜单栏采样，
            // 新视频窗从 alpha=0 淡入到 1，与底下的静态帧自然衔接。
            // A source push may already have opened a sampling hold on this
            // warming window. Keep its opacity until that hold finishes.
            window.alphaValue = 0.0
        }
        window.orderFrontRegardless()
        window.orderBack(nil)
        window.displayIfNeeded()
        if needsFadeIn {
            NSAnimationContext.runAnimationGroup { context in
                // 350ms：静态帧与视频首帧内容一致，稍长的淡入让「静→动」更像一个动作。
                context.duration = 0.35
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                context.allowsImplicitAnimation = true
                window.animator().alphaValue = window.isOpaque ? 1.0 : Self.videoSamplingWindowAlpha
            }
        }
        if let view = window.contentView {
            view.needsDisplay = true
            view.layer?.setNeedsDisplay()
            view.displayIfNeeded()
            if let playerLayer = (view as? WallpaperVideoContainerView)?.playerLayer {
                playerLayer.setNeedsDisplay()
            }
        }
        CATransaction.flush()
        CFRunLoopWakeUp(CFRunLoopGetMain())
        // 注意：不要在这里触发任何菜单栏刷新。菜单栏采样已在切换前的桌面暴露窗口期完成。
    }

    /// 新建窗口首帧就绪后的呈现。
    /// 桌面层 NSWindow 的 animator 在 App 非 key / 菜单栏路径上经常不推进，
    /// 会造成“已经 apply 了，要点一下其它软件才变”。统一瞬时提交。
    private func presentDesktopWallpaperWindow(_ window: NSWindow, animated: Bool) {
        _ = animated
        Self.revealDesktopWallpaperWindow(window)
    }

    /// 状态栏/菜单栏切换后强制把已有桌面视频窗重新提交给 WindowServer。
    /// 菜单 tracking 结束后合帧常被推迟，表现为“逻辑已切，桌面仍是旧采样，要点一下才变”。
    func forceCommitDesktopPresentation(on screens: [NSScreen]? = nil) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.commit", ["screens": screens]); return }

        let targets: [NSScreen]
        if let screens, !screens.isEmpty {
            targets = screens
        } else {
            targets = NSScreen.screens
        }

        if externalRenderingActive {
            for screen in targets {
                let screenID = screen.wallpaperScreenIdentifier
                if externalPendingCommitScreenIDs.contains(screenID) {
                    continue
                }
                guard let screenIndex = externalScreenIndex(for: screen) else { continue }
                externalRenderer.sendCommandFireAndForget(
                    .forceCommit(screen: screenIndex)
                )
            }
            StaticImageWallpaperOverlayManager.shared.keepPresentationFront(on: targets)
            CATransaction.flush()
            CFRunLoopWakeUp(CFRunLoopGetMain())
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for screen in targets {
            let screenID = screen.wallpaperScreenIdentifier
            if let entry = existingVideoWindowEntry(for: screen) {
                // 跨类型预热或尚无首帧的初始窗口不能被提前抬到可见，
                // 否则会覆盖旧 Scene/Web 或直接暴露纯黑底色。
                if pendingCrossTypeVideoScreenIDs.contains(entry.screenID)
                    || pendingCrossTypeVideoScreenIDs.contains(screenID) {
                    continue
                }
                if let container = entry.window.contentView as? WallpaperVideoContainerView,
                   let player = players[entry.screenID] ?? players[screenID],
                   playerItemObservers[entry.screenID] != nil,
                   !container.playerLayer.isReadyForDisplay,
                   player.currentItem?.status != .readyToPlay {
                    continue
                }
                synchronizeWindow(entry.window, to: screen)
                Self.revealDesktopWallpaperWindow(entry.window)
                if let container = entry.window.contentView as? WallpaperVideoContainerView,
                   let player = players[entry.screenID] ?? players[screenID] {
                    // The replacement player can already be warming/fading in
                    // the incoming layer. Rebinding the outgoing layer here
                    // destroys the old frame and turns the crossfade into a cut.
                    if !container.references(player: player) {
                        container.attachPlayer(player)
                    }
                    container.playerLayer.setNeedsDisplay()
                    container.needsDisplay = true
                    container.displayIfNeeded()
                }
                presentedVideoScreenIDs.insert(entry.screenID)
                presentedVideoScreenIDs.insert(screenID)
            }
            StaticImageWallpaperOverlayManager.shared.keepPresentationFront(on: [screen])
        }
        CATransaction.commit()
        CATransaction.flush()
        CFRunLoopWakeUp(CFRunLoopGetMain())

        // 菜单关闭后再提交一次：tracking mode 退出后 WindowServer 才肯刷新 desktop 层。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for screen in targets {
                if let entry = self.existingVideoWindowEntry(for: screen) {
                    Self.revealDesktopWallpaperWindow(entry.window)
                }
            }
            StaticImageWallpaperOverlayManager.shared.keepPresentationFront(on: targets)
            CATransaction.flush()
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            for screen in targets {
                if let entry = self.existingVideoWindowEntry(for: screen) {
                    Self.revealDesktopWallpaperWindow(entry.window)
                }
            }
            CATransaction.flush()
        }
    }

    // MARK: - 音频设备管理

    /// 缓存 Built-in Speaker（或非蓝牙输出设备）的 UID，
    /// 用于静音时将 AVPlayer 音频强制路由到此设备，防止 macOS 因检测到本 App 的音频会话而自动连接 AirPods。
    private var cachedBuiltInOutputDeviceUID: String? = nil

    /// 持久化预览图存储目录（避免被系统清理）
    /// 注意：放在 WallHaven 目录下，与 Cache 分开，避免被清理缓存误删
    private var persistedPosterDirectory: URL {
        if BackgroundRuntimeRole.isIsolatedTest {
            let environment = ProcessInfo.processInfo.environment
            let root = environment["WAIFUX_HELPER_TEST_ROOT"].flatMap { value -> URL? in
                guard !value.isEmpty else { return nil }
                return URL(fileURLWithPath: value, isDirectory: true)
            } ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                "waifux-helper-posters-\(ProcessInfo.processInfo.processIdentifier)",
                isDirectory: true
            )
            let directory = root.appendingPathComponent("WallpaperPosters", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: "/tmp")
        let dir = appSupport.appendingPathComponent("WallHaven", isDirectory: true)
            .appendingPathComponent("WallpaperPosters", isDirectory: true)
        // 确保目录存在
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 获取指定屏幕的 poster URL（多屏场景下的正确入口）
    func posterURL(for screen: NSScreen) -> URL? {
        posterURLByScreen[screen.wallpaperScreenIdentifier]
            ?? WallpaperScreenIdentity.value(
                in: posterURLByScreenFingerprint,
                forFingerprint: screen.wallpaperScreenFingerprint
            )
    }

    /// 仅更新指定屏幕的静态 poster（不重建播放器）。
    /// 用于调度器先切换视频、后台补齐封面后写回系统桌面底图。
    func updatePosterURL(
        _ posterURL: URL,
        for screen: NSScreen,
        expectedVideoURL: URL? = nil
    ) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.poster", ["poster": posterURL, "screen": screen, "expected": expectedVideoURL]); return }

        let screenID = screen.wallpaperScreenIdentifier
        if let owner = videoSamplingOwnershipByScreen[screenID],
           !WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(owner, screenID: screenID) { return }
        if let expectedVideoURL {
            guard assignedVideoURL(for: screen)?.standardizedFileURL == expectedVideoURL.standardizedFileURL else {
                return
            }
        }
        posterURLByScreen[screenID] = posterURL
        posterURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = posterURL
        currentPosterURL = posterURL
        _ = loadPosterImageSync(from: posterURL)
        if shouldSkipStaticPosterForDynamicLockScreen, isSystemWallpaperSyncEnabled,
           posterURL.isFileURL, !isScreenLocked, !externalRenderingActive {
            scheduleLateExtensionPosterSampling(posterURL, for: screen)
        } else if posterURL.isFileURL {
            applyPosterAsDesktopWallpaperSync(posterURL, targetScreen: screen)
        } else {
            setPosterAsDesktopWallpaper(posterURL, targetScreen: screen)
        }
        syncExternalPosterPath(for: screen, posterURL: posterURL)
        persistState()
    }

    private func scheduleLateExtensionPosterSampling(_ posterURL: URL, for screen: NSScreen) {
        // 锁屏选择已启用时保留系统桌面，不再通过扩展采样海报。
    }

    private func syncExternalPosterPath(for screen: NSScreen, posterURL: URL?) {
        guard externalRenderingActive,
              let screenIndex = externalScreenIndex(for: screen) else {
            return
        }

        if let posterURL, posterURL.isFileURL {
            externalRenderer.sendCommandFireAndForget(
                .updatePoster(screen: screenIndex, path: posterURL.path)
            )
            return
        }

        guard let posterURL else {
            externalRenderer.sendCommandFireAndForget(
                .updatePoster(screen: screenIndex, path: nil)
            )
            return
        }

        let expectedScreenID = screen.wallpaperScreenIdentifier
        Task { @MainActor [weak self] in
            guard let self,
                  let localURL = await self.materializeExternalPoster(
                      posterURL,
                      screenID: expectedScreenID
                  ),
                  self.externalRenderingActive,
                  let currentScreen = NSScreen.screens.first(where: {
                      $0.wallpaperScreenIdentifier == expectedScreenID
                  }),
                  self.posterURL(for: currentScreen)?.standardizedFileURL == posterURL.standardizedFileURL,
                  let screenIndex = self.externalScreenIndex(for: currentScreen) else {
                return
            }
            self.externalRenderer.sendCommandFireAndForget(
                .updatePoster(screen: screenIndex, path: localURL.path)
            )
        }
    }

    private func materializeExternalPoster(
        _ url: URL,
        screenID: String
    ) async -> URL? {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let cacheKey = digest.map { String(format: "%02x", $0) }.joined()
        let cacheName = "renderer_poster_\(cacheKey).jpg"
        let destination = persistedPosterDirectory.appendingPathComponent(cacheName)
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        guard let image = await loadPosterImage(from: url),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(
                  using: .jpeg,
                  properties: [.compressionFactor: 0.92]
              ) else {
            AppLogger.error(.wallpaper, "外部视频 poster 素材化失败", metadata: [
                "screenID": screenID,
                "url": url.absoluteString
            ])
            return nil
        }
        do {
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            AppLogger.error(.wallpaper, "外部视频 poster 写入失败", metadata: [
                "screenID": screenID,
                "error": error.localizedDescription
            ])
            return nil
        }
    }

    /// 返回明确分配给指定屏幕的视频，不回退到旧的全局状态。
    ///
    /// 用于需要严格按屏聚合状态的调用方，避免某一屏的视频被误判到其它屏幕。
    func assignedVideoURL(for screen: NSScreen) -> URL? {
        videoURLByScreen[screen.wallpaperScreenIdentifier] ??
        WallpaperScreenIdentity.value(
            in: videoURLByScreenFingerprint,
            forFingerprint: screen.wallpaperScreenFingerprint
        )
    }

    /// 获取指定屏幕应播放的视频 URL。
    /// 保留 `currentVideoURL` 回退以兼容尚未迁移到每屏状态的旧调用方。
    func videoURL(for screen: NSScreen) -> URL? {
        assignedVideoURL(for: screen) ?? currentVideoURL
    }

    /// 外接屏重连时按物理指纹恢复之前分配给这块屏的视频壁纸。
    func restorePreviousVideoWallpaperIfAvailable(for screen: NSScreen) async -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return (try? await BackgroundRuntimeBridge.request("video.restorePrevious", ["screen": screen])["success"] as? Bool) ?? false }

        let screenID = screen.wallpaperScreenIdentifier
        let fingerprint = screen.wallpaperScreenFingerprint
        let hasPreviousState = videoTargetScreenIDs.contains(screenID)
            || WallpaperScreenIdentity.containsFingerprint(
                videoTargetScreenFingerprints,
                matching: fingerprint
            )
            || videoURLByScreen[screenID] != nil
            || WallpaperScreenIdentity.value(
                in: videoURLByScreenFingerprint,
                forFingerprint: fingerprint
            ) != nil
        guard hasPreviousState else { return false }

        relinkDisplayStateForCurrentScreens()
        videoTargetScreenIDs.insert(screenID)
        videoTargetScreenFingerprints.insert(fingerprint)

        guard videoURLByScreen[screenID] != nil
            || videoURLByScreenFingerprint[fingerprint] != nil
            || currentVideoURL != nil else {
            return false
        }

        do {
            if useExternalVideoRenderer {
                guard let videoURL = videoURL(for: screen) else { return false }
                try await applyVideoWallpaperViaExternalRenderer(
                    from: videoURL,
                    posterURL: posterURL(for: screen),
                    muted: isMuted,
                    targetScreen: screen,
                    usesSharedVideoDecoder: usesSharedVideoDecoder,
                    animatedTransition: false,
                    forceRebuild: false
                )
            } else {
                try rebuildWindows(targetScreen: screen)
            }
            persistState()
            print("[VideoWallpaperManager] Restored previous video wallpaper for reconnected display: \(screen.localizedName)")
            return true
        } catch {
            print("[VideoWallpaperManager] Failed to restore previous video wallpaper for \(screen.localizedName): \(error.localizedDescription)")
            return false
        }
    }

    /// Drops only the disconnected display's persisted association. This must not
    /// stop players or alter mappings for any remaining display.
    func discardPersistedWallpaperState(screenID: String, fingerprint: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.discard", ["id": screenID, "fingerprint": fingerprint]); return }

        videoTargetScreenIDs.remove(screenID)
        videoTargetScreenFingerprints.remove(fingerprint)
        videoURLByScreen.removeValue(forKey: screenID)
        videoURLByScreenFingerprint.removeValue(forKey: fingerprint)
        posterURLByScreen.removeValue(forKey: screenID)
        posterURLByScreenFingerprint.removeValue(forKey: fingerprint)
        volumeByScreen.removeValue(forKey: screenID)
        volumeByScreenFingerprint.removeValue(forKey: fingerprint)
        onEndModeScreens.remove(screenID)
        syncCurrentVideoURL()
        currentPosterURL = posterURLByScreen.values.first ?? posterURLByScreenFingerprint.values.first
        persistState()
    }

    /// 是否有任何屏幕正在运行视频壁纸（内部 guard 使用，不依赖全局单例）
    private var hasActiveVideoWallpaper: Bool {
        !videoURLByScreen.isEmpty || !videoURLByScreenFingerprint.isEmpty
    }

    /// 将 `currentVideoURL` 与每屏视频状态同步，
    /// 确保 UI 层通过 `@Published` 观察到的值与实际状态一致。
    private func syncCurrentVideoURL() {
        if videoURLByScreen.isEmpty && videoURLByScreenFingerprint.isEmpty {
            currentVideoURL = nil
            playbackRate = 1.0
        } else {
            currentVideoURL = videoURLByScreen.values.first ?? videoURLByScreenFingerprint.values.first
            if let currentVideoURL {
                playbackRate = storedPlaybackRate(for: currentVideoURL)
            }
        }
    }

    /// 当前持久化的预览图路径（兼容旧代码，返回第一个找到的 poster）
    private var persistedPosterURL: URL? {
        guard let posterURL = posterURLByScreen.values.first else { return nil }
        let fileName = "poster_\(posterURL.lastPathComponent)"
        return persistedPosterDirectory.appendingPathComponent(fileName)
    }

    // 防止重复重建（@MainActor 保证串行访问，无需 NSLock）
    private var isRebuilding = false
    private var pendingRebuildWorkItem: DispatchWorkItem?
    /// 上一次收到屏幕参数通知时的完整屏幕布局。仅当布局真的发生变化时，
    /// 才把热插拔视为原生视频解码管线边界，避免普通 AppKit 通知触发重建。
    private var lastObservedScreenConfigurations: Set<ScreenConfigurationSignature> = []
    /// 外置渲染器在 1.5s 防抖窗口内是否观测到真实显示器配置变化，防止紧随其后的
    /// visibleFrame 抖动通知把第一次真实变化冲掉。
    private var pendingExternalDisplayConfigurationChanged = false
    /// 屏幕参数通知的日志去重状态。`didChangeScreenParametersNotification` 在唤醒/
    /// 显示器热插拔时会被系统在 1 秒内连发几十次，通知风暴下配合屏幕级联回调可达
    /// 每秒数百次。日志本身不是问题根源，但每次都要拼 metadata 并写盘，实测曾把
    /// 一天的量刷到近万条、把真错误淹掉，因此同签名的连续通知降级为 debug。
    /// 与 ExternalDisplayConnectionCoordinator 的同名处理保持一致（15s 窗口）。
    private var lastLoggedScreenSignature: String?
    private var lastLoggedScreenSignatureAt = Date.distantPast
    /// 独立于 screenParametersChanged 的唤醒重建 work item，防止唤醒时序竞争
    private var pendingWakeRebuildWorkItem: DispatchWorkItem?
    /// Space 切换动画结束后的延迟可见性复查（macOS 27 WindowManager 偶发把桌面层窗留在旧 Space）
    private var pendingSpaceReassertWorkItem: DispatchWorkItem?
    private var externalWakeRecoveryTask: Task<Void, Never>?
    private var externalWakeRecoveryGeneration: UInt64 = 0
    private var externalPlaybackSuspendedAt: Date?
    private var externalWakeNeedsDisplayReconfigure = false
    private var externalWakeNeedsPipelineRecovery = false
    private var lastAppliedScreenConfigurations: [ScreenConfigurationSignature] = []
    /// Pause/resume commands used to be fire-and-forget. A rapid "pause, then
    /// next" could let the old pause arrive after the next renderer `set`,
    /// freezing the incoming pipeline before it produced a drawable.
    private var externalPlaybackControlTask: Task<Void, Never>?
    private var externalPlaybackControlGeneration: UInt64 = 0

    private var remotePausedScreenIDs = Set<String>()
    private var isTerminating = false
    private var remotePlayingScreenIDs = Set<String>()
    private var remoteActiveScreenIDs = Set<String>()

    func backgroundSnapshot() -> [String: Any] {
        var values: [String: Any] = [
            "muted": isMuted, "paused": isPaused, "volume": volume,
            "nativePlayerCount": players.count, "nativeWindowCount": windows.count,
            "rate": playbackRate, "change": NSNumber(value: wallpaperChangeCount),
            "external": externalRenderingActive, "useExternal": useExternalVideoRenderer,
            "active": activeScreens.map(\.wallpaperScreenIdentifier),
            "playing": Array(playingScreenIDs),
            "pausedScreens": activeScreens.filter { isPaused(on: $0) }.map(\.wallpaperScreenIdentifier),
            "videos": videoURLByScreen.mapValues(\.absoluteString),
            "posters": posterURLByScreen.mapValues(\.absoluteString),
            "volumes": volumeByScreen, "rates": playbackRateByPath,
            "sizes": videoSizes.mapValues { [Double($0.width), Double($0.height)] }
        ]
        values["url"] = currentVideoURL?.absoluteString
        values["poster"] = currentPosterURL?.absoluteString
        if BackgroundRuntimeRole.isIsolatedTest {
            values["leakAuditTimerRunning"] = playerLeakAuditTimer != nil
            values["leakAuditEntryCount"] = playerLeakAuditEntries.count
            values["uniqueNativePlayerCount"] = Set(players.values.map(ObjectIdentifier.init)).count
            values["nativePlayerRates"] = players.mapValues { Double($0.rate) }
        }
        return values
    }

    private func receiveBackgroundSnapshot(_ snapshot: [String: Any]) {
        guard let values = snapshot["video"] as? [String: Any] else { return }
        videoURLByScreen = (values["videos"] as? [String: String] ?? [:]).compactMapValues(URL.init(string:))
        posterURLByScreen = (values["posters"] as? [String: String] ?? [:]).compactMapValues(URL.init(string:))
        videoURLByScreenFingerprint = [:]
        posterURLByScreenFingerprint = [:]
        volumeByScreen = values["volumes"] as? [String: Double] ?? [:]
        playbackRateByPath = values["rates"] as? [String: Double] ?? [:]
        videoSizes = (values["sizes"] as? [String: [Double]] ?? [:]).compactMapValues { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
        remoteActiveScreenIDs = Set(values["active"] as? [String] ?? [])
        remotePlayingScreenIDs = Set(values["playing"] as? [String] ?? [])
        remotePausedScreenIDs = Set(values["pausedScreens"] as? [String] ?? [])
        externalRenderingActive = values["external"] as? Bool ?? false
        useExternalVideoRenderer = values["useExternal"] as? Bool ?? false
        currentVideoURL = (values["url"] as? String).flatMap(URL.init(string:))
        currentPosterURL = (values["poster"] as? String).flatMap(URL.init(string:))
        isMuted = values["muted"] as? Bool ?? true
        isPaused = values["paused"] as? Bool ?? false
        volume = values["volume"] as? Double ?? 1
        playbackRate = values["rate"] as? Double ?? 1
        wallpaperChangeCount = (values["change"] as? NSNumber)?.uint64Value ?? 0
    }

    private init() {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.observe { [weak self] snapshot in self?.receiveBackgroundSnapshot(snapshot) }
            return
        }

        // 恢复静音偏好（独立于视频壁纸状态，场景/Web 壁纸同样生效）
        if WaifuXPreferences.shared.object(forKey: "wallpaper_is_muted") != nil {
            isMuted = WaifuXPreferences.shared.bool(forKey: "wallpaper_is_muted")
        }
        loadPlaybackRates()
        externalRenderer.eventHandler = { [weak self] event in
            self?.handleExternalRendererEvent(event)
        }
        // 尽早建立锁屏/睡眠状态源，确保 helper 晚启动时能从共享文件读到
        // 当前状态，而不是在首次 set 时短暂误播。
        _ = LockScreenWallpaperService.shared
        lastObservedScreenConfigurations = Set(
            NSScreen.screens.map(ScreenConfigurationSignature.init(screen:))
        )
        setupNotificationObservers()
        configureAudioSession()
    }

    private func handleExternalRendererEvent(_ event: VideoRendererEvent) {
        switch event {
        case .ready:
            externalRendererRestartAttempt = 0
            externalRendererRestartWorkItem?.cancel()
            externalRendererRestartWorkItem = nil
        case .windowCreated(_, let stableScreenID, let requestID):
            if let screen = externalScreen(
                for: -1,
                stableScreenID: stableScreenID
            ) {
                let screenID = screen.wallpaperScreenIdentifier
                if requestID == nil || externalRequestIDByScreenID[screenID] == requestID {
                    rememberExternalOwnedScreen(screen)
                }
            } else if let stableScreenID {
                externalOwnedScreenIDs.insert(stableScreenID)
            }
        case .stopped(_, let stableScreenID, _):
            if let screen = externalScreen(
                for: -1,
                stableScreenID: stableScreenID
            ) {
                let screenID = screen.wallpaperScreenIdentifier
                externalOwnedScreenIDs.remove(screenID)
                externalPresentedScreenIDs.remove(screenID)
                externalFirstFrameReadyScreenIDs.remove(screenID)
            } else if let stableScreenID {
                externalOwnedScreenIDs.remove(stableScreenID)
                externalPresentedScreenIDs.remove(stableScreenID)
                externalFirstFrameReadyScreenIDs.remove(stableScreenID)
            }
        case .firstFrameReady(let screenIndex, let stableScreenID, let requestID):
            guard let screen = externalScreen(
                for: screenIndex,
                stableScreenID: stableScreenID
            ) else {
                AppLogger.error(.wallpaper, "video-renderer 首帧事件屏幕索引无效: \(screenIndex)")
                return
            }
            let screenID = screen.wallpaperScreenIdentifier
            guard let requestID,
                  externalRequestIDByScreenID[screenID] == requestID else {
                AppLogger.debug(.wallpaper, "忽略过期 video-renderer 首帧事件", metadata: [
                    "screenID": screenID,
                    "requestID": requestID ?? "nil",
                    "currentRequestID": externalRequestIDByScreenID[screenID] ?? "nil"
                ])
                return
            }
            rememberExternalPresentedScreen(screen)
            AppLogger.info(.wallpaper, "video-renderer 首帧就绪", metadata: [
                "screenID": screenID,
                "screenIndex": screenIndex,
                "requestID": requestID
            ])
            // A cross-type video may report its first drawable while its
            // window remains intentionally hidden behind Scene/Web/static.
            // Keep its poster installed until the snapshot-backed commit
            // reveals that window, so no compositor frame can expose black.
            if !externalPendingCommitScreenIDs.contains(screenID),
               !externalIsPaused(screenID: screen.wallpaperScreenIdentifier) {
                hidePosterImage(for: screen.wallpaperScreenIdentifier)
            }
            scheduleDisplaySwitchStableRelease(
                screenID: screenID,
                reason: "externalFirstFrameReady"
            )
        case .playbackEnded(let screenIndex, let stableScreenID, let requestID):
            guard !BackgroundRuntimeRole.isIsolatedTest else { return }
            guard let screen = externalScreen(
                for: screenIndex,
                stableScreenID: stableScreenID
            ) else {
                AppLogger.error(.wallpaper, "video-renderer 播放结束事件屏幕索引无效: \(screenIndex)")
                return
            }
            guard requestID == externalRequestIDByScreenID[screen.wallpaperScreenIdentifier] else {
                return
            }
            // renderer 已在发送结束事件前同步盖住 poster。这里不能再异步补发
            // showPoster，否则旧视频的命令可能在新视频 set 后晚到并覆盖新画面。
            DistributedNotificationCenter.default().postNotificationName(
                WallpaperSchedulerService.videoPlaybackEndedNotification,
                object: nil,
                userInfo: [
                    "screenID": screen.wallpaperScreenIdentifier
                ],
                deliverImmediately: true
            )
        case .error(let screenIndex, let stableScreenID, let requestID, let message):
            AppLogger.error(
                .wallpaper,
                "video-renderer error screen=\(screenIndex.map(String.init) ?? "nil") id=\(stableScreenID ?? "nil") request=\(requestID ?? "nil"): \(message)"
            )
            // 共享解码首帧超时的保险丝：该屏降级为独立解码器重试一次。
            // 交接中的屏也走这里，避免 10s 黑窗后还要再等 30s rollback。
            if message.contains("first frame timeout"),
               let requestID,
               let screen = externalScreen(
                   for: screenIndex ?? -1,
                   stableScreenID: stableScreenID
               ) {
                Task { @MainActor [weak self] in
                    await self?.retryExternalScreenWithDedicatedDecoder(
                        screen: screen,
                        failedRequestID: requestID
                    )
                }
            }
        case .terminated(let status, let expected):
            guard !expected else { return }
            externalFirstFrameReadyScreenIDs.removeAll()
            externalPresentedScreenIDs.removeAll()
            externalOwnedScreenIDs.removeAll()
            scheduleExternalRendererRestart(afterExitStatus: status)
        }
    }

    /// 共享解码首帧超时后的保险丝：对该屏单独重发 set（forceNewPipeline + 新 requestID）。
    /// 子进程 findReusablePlayerComponents 的 requestID 过滤会让它拿到独立 player，
    /// `shared` 字段保持原值，不扰乱其他屏的共享语义。
    /// 交接中的屏同样重试：新 set 会保住旧窗，避免黑场后空等 rollback。
    private func retryExternalScreenWithDedicatedDecoder(
        screen: NSScreen,
        failedRequestID: String
    ) async {
        let screenID = screen.wallpaperScreenIdentifier
        guard externalRenderingActive,
              externalRenderer.isRunning,
              externalRequestIDByScreenID[screenID] == failedRequestID,
              !externalFallbackAttemptedScreenIDs.contains(screenID),
              let videoURL = videoURLByScreen[screenID],
              let screenIndex = externalScreenIndex(for: screen) else {
            return
        }
        externalFallbackAttemptedScreenIDs.insert(screenID)

        let newRequestID = UUID().uuidString
        let posterURL = posterURLByScreen[screenID]
        let schedulerConfig = WallpaperSchedulerService.shared.config
            .resolvedDisplayConfig(for: screenID)
        let isOnEndMode = schedulerConfig.isEnabled && schedulerConfig.isOnEndMode
        let hdrMetadataEnabled = WaifuXPreferences.shared
            .object(forKey: "hdr_enabled") as? Bool ?? false
        let playbackURL = resolvedExternalPlaybackURL(for: videoURL, screen: screen)

        externalRequestIDByScreenID[screenID] = newRequestID
        let cmd = VideoRendererProcessController.Command.set(
            screen: screenIndex,
            screenID: screenID,
            requestID: newRequestID,
            path: playbackURL.path,
            posterPath: posterURL?.isFileURL == true ? posterURL?.path : nil,
            frame: screen.frame,
            muted: isMuted,
            volume: volume(for: screen),
            looping: !isOnEndMode,
            shared: usesSharedVideoDecoder,
            forceNewPipeline: true,
            hdrMetadataEnabled: hdrMetadataEnabled,
            deferredPresentation: externalLiveVideoScreenIDs.contains(screenID),
            transitionDuration: 0,
            globalPaused: isPaused,
            screenPaused: externalPausedScreenIDs.contains(screenID),
            globalDisplaySyncEnabled: WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled,
            rate: playbackRate(for: videoURL)
        )
        let response = await externalRenderer.sendCommand(
            cmd,
            screen: screenIndex,
            timeout: Self.externalRendererSetCommandTimeout
        )
        AppLogger.info(.wallpaper, "外部视频首帧超时，已降级独立解码重试", metadata: [
            "screenID": screenID,
            "screenIndex": screenIndex,
            "response": response ?? "nil"
        ])
    }

    private func scheduleExternalRendererRestart(afterExitStatus status: Int32) {
        guard externalRenderingActive, hasActiveVideoWallpaper else { return }
        externalRendererRestartWorkItem?.cancel()
        externalRendererRestartAttempt += 1
        // 无值守重启熔断：系统内存压力下 daemon 会被反复杀死，此前的无上限重启
        // （退避封顶 2s）会变成每 2s 一轮「拉起 daemon → 重建每屏解码管线 → 被杀」
        // 的搅拌器，主动阻止系统恢复，内存持续增长直到系统卡死（2026-09-05 用户实测）。
        // 达到上限后放弃，等待用户下一次操作（切换/停止壁纸会复位计数）。
        guard externalRendererRestartAttempt <= Self.externalRendererRestartMaxAttempts else {
            AppLogger.error(.wallpaper, "video-renderer 连续重启失败达到上限，停止自动重启", metadata: [
                "status": status,
                "attempts": externalRendererRestartAttempt,
                "maxAttempts": Self.externalRendererRestartMaxAttempts
            ])
            print("[VideoWallpaperManager] ⚠️ video-renderer 连续重启失败 \(externalRendererRestartAttempt) 次，停止自动重启；重新设置或关闭壁纸后自动恢复")
            return
        }
        // First crash: restart immediately. Later crashes stay under 2s so a
        // flapping helper cannot leave the desktop black for 10 seconds.
        let delay = min(2.0, Double(max(0, externalRendererRestartAttempt - 1)) * 0.25)
        AppLogger.error(.wallpaper, "video-renderer 意外退出，准备重启", metadata: [
            "status": status,
            "attempt": externalRendererRestartAttempt,
            "delay": delay
        ])

        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.externalRenderingActive,
                  self.hasActiveVideoWallpaper,
                  !self.externalRenderer.isRunning else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard await self.externalRenderer.startDaemon() else {
                    self.scheduleExternalRendererRestart(afterExitStatus: status)
                    return
                }
                await self.reconfigureExternalRendererForCurrentScreens(
                    reason: "rendererRestart",
                    clearExistingRendererState: false
                )
            }
        }
        externalRendererRestartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelExternalRendererRestart() {
        externalRendererRestartWorkItem?.cancel()
        externalRendererRestartWorkItem = nil
        externalRendererRestartAttempt = 0
    }

    /// renderer「活而不答」（进程存活但 IPC 无响应）时强制换代：杀掉重启并
    /// 清空随 daemon 生命周期的交接状态。旧逻辑只在进程真正退出后才重启，
    /// 卡而不死的 daemon 永远不会被替换，导致所有切换静默失败、只能手动
    /// 杀进程——这里是该楔死态的根治点。
    @discardableResult
    private func forceRecycleExternalRenderer(reason: String) async -> Bool {
        AppLogger.error(.wallpaper, "video-renderer 无响应，强制换代重启", metadata: [
            "reason": reason
        ])
        externalRenderer.stopDaemon()
        externalFirstFrameReadyScreenIDs.removeAll()
        externalPresentedScreenIDs.removeAll()
        externalOwnedScreenIDs.removeAll()
        externalPendingCommitScreenIDs.removeAll()
        cancelExternalRendererRestart()
        return await externalRenderer.startDaemon()
    }

    /// `wallpaper-video-renderer` 使用 NSScreen.screens 的索引作为 IPC 屏幕标识。
    /// screenID 短暂变化时按物理指纹回退，避免副屏重连后命令打到错误窗口。
    private func externalScreenIndex(for screen: NSScreen) -> Int? {
        if let index = WallpaperScreenIdentity.stableIndex(of: screen) {
            return index
        }
        return NSScreen.screensOrderedForDisplay.firstIndex(where: {
            $0.wallpaperScreenFingerprint == screen.wallpaperScreenFingerprint
        })
    }

    private func externalScreen(for index: Int) -> NSScreen? {
        let orderedScreens = NSScreen.screensOrderedForDisplay
        guard orderedScreens.indices.contains(index) else { return nil }
        return orderedScreens[index]
    }

    private func externalScreen(
        for index: Int,
        stableScreenID: String?
    ) -> NSScreen? {
        if let stableScreenID {
            if let screen = NSScreen.screensOrderedForDisplay.first(where: {
                $0.wallpaperScreenIdentifier == stableScreenID
            }) {
                return screen
            }
            if let screen = NSScreen.screensOrderedForDisplay.first(where: {
                $0.wallpaperScreenFingerprint == stableScreenID
            }) {
                return screen
            }
            if let existingID = externalOwnedScreenIDs.first(where: {
                $0 == stableScreenID
            }),
               let screen = NSScreen.screensOrderedForDisplay.first(where: {
                   $0.wallpaperScreenIdentifier == existingID
                       || $0.wallpaperScreenFingerprint == existingID
               }) {
                return screen
            }
        }
        if index >= 0, let screen = externalScreen(for: index) {
            return screen
        }
        return nil
    }

    private func externalTargetScreens() -> [NSScreen] {
        let targets = screensForVideoWallpaperTargets()
        if !targets.isEmpty {
            return targets
        }
        let hasExplicitTargets = !videoTargetScreenIDs.isEmpty
            || !videoTargetScreenFingerprints.isEmpty
        return externalRenderingActive && !hasExplicitTargets
            ? NSScreen.screensOrderedForDisplay
            : []
    }

    private func rememberExternalOwnedScreen(_ screen: NSScreen) {
        externalOwnedScreenIDs.insert(screen.wallpaperScreenIdentifier)
        externalOwnedScreenIDs.insert(screen.wallpaperScreenFingerprint)
    }

    private func rememberExternalPresentedScreen(_ screen: NSScreen) {
        rememberExternalOwnedScreen(screen)
        externalPresentedScreenIDs.insert(screen.wallpaperScreenIdentifier)
        externalPresentedScreenIDs.insert(screen.wallpaperScreenFingerprint)
        externalFirstFrameReadyScreenIDs.insert(screen.wallpaperScreenIdentifier)
        externalFirstFrameReadyScreenIDs.insert(screen.wallpaperScreenFingerprint)
    }

    private func externalIsPaused(screenID: String) -> Bool {
        isPaused || externalPausedScreenIDs.contains(screenID)
    }

    /// 播完即换：把调度器预演出的下一条视频推给 renderer 预建解码管线
    /// （preroll 暖机），让切换时的首帧等待完全藏进当前视频的播放期内。
    /// 延迟一拍发射：applyItem 返回后调度器才写入 lastChangedItemIDs，
    /// 立即预演会拿到旧状态、把「当前这张」误当成下一张。
    private func prewarmNextOnEndWallpaperForExternalRenderer() {
        guard useExternalVideoRenderer else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.externalRenderer.isRunning else { return }
            let scheduler = WallpaperSchedulerService.shared
            let hdrMetadataEnabled = WaifuXPreferences.shared
                .object(forKey: "hdr_enabled") as? Bool ?? false
            for screen in self.externalTargetScreens() {
                let screenID = screen.wallpaperScreenIdentifier
                guard self.videoTargetScreenIDs.contains(screenID),
                      let screenIndex = self.externalScreenIndex(for: screen),
                      let nextURL = scheduler.peekNextOnEndPlaybackURL(for: screenID)
                else { continue }
                let playbackURL = self.resolvedExternalPlaybackURL(
                    for: nextURL,
                    screen: screen
                )
                self.externalRenderer.sendCommandFireAndForget(.prewarm(
                    screen: screenIndex,
                    path: playbackURL.path,
                    volume: self.volume(for: screen),
                    hdrMetadataEnabled: hdrMetadataEnabled
                ))
            }
        }
    }

    private func resolvedExternalPlaybackURL(
        for sourceURL: URL,
        screen: NSScreen
    ) -> URL {
        let targetFPS = frameInterpolationTargetFPS(for: screen)
        guard let record = VideoOptimizationQueueService.shared.completedRecord(
            videoURL: sourceURL,
            satisfying: targetFPS
        ) else {
            return sourceURL
        }
        let candidate = URL(fileURLWithPath: record.videoPath)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : sourceURL
    }

    private func setupNotificationObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // 可视区域 crop 变更（菜单调节 / overlay 拖拽）
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCropDidChange),
            name: DisplayCropSettingsStore.cropDidChangeNotification,
            object: nil
        )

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

        // 系统休眠（合盖、Apple 菜单 > 睡眠）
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

        // 监听锁屏/解锁通知
        DistributedNotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )

        DistributedNotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleVideoOptimizationFileReplacement(_:)),
            name: .videoOptimizationFileDidReplace,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleActiveSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handlePlaybackEnvironmentChange),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleVideoWindowVisibility(_:)),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleNativeRateChange(_:)),
            name: AVPlayer.rateDidChangeNotification,
            object: nil
        )

        // macOS 26+：监听 WallpaperExtension 锁屏镜像实例状态变化
        if #available(macOS 26.0, *) {
            observeExtensionStateChanges()
        }
    }

    @objc nonisolated private func handlePlaybackEnvironmentChange() {
        DispatchQueue.main.async { [weak self] in
            self?.scheduleWakePlaybackWatchdog(reason: "appActivated", coalesce: true)
        }
    }

    @objc nonisolated private func handleVideoWindowVisibility(_ notification: Notification) {
        // 最小化最后一个窗口时，前台应用可能不变。仅检查重新露出的已交付视频窗。
        guard let window = notification.object as? WallpaperVideoWindow else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window.occlusionState.contains(.visible),
                  self.presentedVideoScreenIDs.contains(where: { self.windows[$0] === window }) else { return }
            self.scheduleWakePlaybackWatchdog(reason: "desktopVisible", coalesce: true)
        }
    }

    @objc nonisolated private func handleNativeRateChange(_ notification: Notification) {
        guard let player = notification.object as? AVQueuePlayer else { return }
        // 通知可能来自 AVFoundation 工作线程。等本轮暂停/换片记账完成再判定。
        DispatchQueue.main.async { [weak self, weak player] in
            guard let self, let player, player.rate == 0,
                  self.players.contains(where: { id, current in
                      current === player && self.canCheckPlayback(screenID: id, player: player)
                  }) else { return }
            self.scheduleWakePlaybackWatchdog(reason: "unexpectedZeroRate", coalesce: true)
        }
    }

    @objc private func handleActiveSpaceChanged() {
        guard !isTerminating, !isScreenLocked, isVideoWallpaperActive else { return }
        reassertVideoWindowsOnCurrentSpace()
        scheduleWakePlaybackWatchdog(reason: "spaceChanged", coalesce: true)
        pendingSpaceReassertWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.reassertVideoWindowsOnCurrentSpace()
        }
        pendingSpaceReassertWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
    }

    private func reassertVideoWindowsOnCurrentSpace() {
        guard BackgroundRuntimeRole.isHelper,
              !isTerminating,
              !isScreenLocked,
              isVideoWallpaperActive else { return }

        if externalRenderingActive {
            for screen in activeScreens {
                let screenID = screen.wallpaperScreenIdentifier
                guard !externalPendingCommitScreenIDs.contains(screenID),
                      let screenIndex = externalScreenIndex(for: screen) else { continue }
                externalRenderer.sendCommandFireAndForget(.forceCommit(screen: screenIndex))
            }
            return
        }

        guard !windows.isEmpty else { return }
        let ownPID = Int(getpid())
        let onscreenWindowNumbers: Set<Int>
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            onscreenWindowNumbers = Set(list.compactMap { entry in
                guard entry[kCGWindowOwnerPID as String] as? Int == ownPID else { return nil }
                return entry[kCGWindowNumber as String] as? Int
            })
        } else {
            return
        }

        let targetLevel: NSWindow.Level = isImmersionModeActive
            ? ImmersionModeManager.wallpaperWindowLevel
            : .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        var reasserted = false
        for (screenID, window) in windows {
            guard presentedVideoScreenIDs.contains(screenID),
                  !pendingCrossTypeVideoScreenIDs.contains(screenID),
                  window.alphaValue > 0.01 else { continue }
            guard !onscreenWindowNumbers.contains(window.windowNumber) else { continue }
            AppLogger.error(.wallpaper, "Video window absent from current Space; reasserting", metadata: [
                "screenID": screenID,
                "windowNumber": window.windowNumber,
                "level": window.level.rawValue
            ])
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.level = targetLevel
            window.orderFrontRegardless()
            window.displayIfNeeded()
            reasserted = true
        }
        if reasserted {
            CATransaction.flush()
        }
    }

    /// 队列只报告文件被原地替换；播放器在这里确认该路径仍属于当前屏幕后才刷新。
    @objc private func handleVideoOptimizationFileReplacement(_ notification: Notification) {
        guard let videoURL = notification.object as? URL else { return }
        let replacementKind = (notification.userInfo?[VideoOptimizationFileReplacementKind.userInfoKey] as? String)
            .flatMap(VideoOptimizationFileReplacementKind.init(rawValue:))
        reloadPlaybackAfterInPlaceReplacement(
            videoURL: videoURL,
            markAsInterpolated: replacementKind == .frameInterpolation
        )
    }

    @MainActor
    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default.removeObserver(self)
        pendingRebuildWorkItem?.cancel()
        pendingRebuildWorkItem = nil
        pendingWakeRebuildWorkItem?.cancel()
        pendingWakeRebuildWorkItem = nil
        pendingSpaceReassertWorkItem?.cancel()
        pendingSpaceReassertWorkItem = nil
        externalWakeRecoveryTask?.cancel()
        externalWakeRecoveryTask = nil
    }

    // MARK: - Audio Session Management

    /// 获取系统 Built-in Speaker（或第一个非蓝牙输出设备）的 UID。
    /// 用于静音时通过 `AVPlayer.audioOutputDeviceUniqueID` 将音频强制路由到该设备，
    /// 使 macOS 不会因检测到本 App 的音频会话而自动连接 AirPods 等蓝牙设备。
    private func findBuiltInOutputDeviceUID() -> String? {
        if let cached = cachedBuiltInOutputDeviceUID { return cached }

        var propertySize: UInt32 = 0
        var devicesProperty = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesProperty,
            0, nil,
            &propertySize
        ) == noErr, propertySize > 0 else { return nil }

        let deviceCount = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesProperty,
            0, nil,
            &propertySize, &deviceIDs
        ) == noErr else { return nil }

        for deviceID in deviceIDs {
            guard deviceID != kAudioObjectUnknown else { continue }

            // 确保设备有输出能力
            var outputStreamProperty = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var outputStreamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(
                deviceID,
                &outputStreamProperty,
                0, nil,
                &outputStreamSize
            ) == noErr, outputStreamSize > 0 else { continue }

            // 获取设备 UID（CFStringRef）
            var uidProperty = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uidRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(
                deviceID,
                &uidProperty,
                0, nil,
                &uidSize, &uidRef
            ) == noErr, let retainedUID = uidRef?.takeRetainedValue() as String? else { continue }

            let uid = retainedUID

            // 优先选择 Built-In Speaker（非蓝牙设备）
            if uid.localizedCaseInsensitiveContains("built") || uid.localizedCaseInsensitiveContains("speaker") {
                cachedBuiltInOutputDeviceUID = uid
                return uid
            }

            // 兜底：跳过蓝牙设备，选择第一个可用输出设备
            if !uid.localizedCaseInsensitiveContains("bluetooth")
                && !uid.localizedCaseInsensitiveContains("airpods")
                && !uid.localizedCaseInsensitiveContains("beats") {
                if cachedBuiltInOutputDeviceUID == nil {
                    cachedBuiltInOutputDeviceUID = uid
                }
            }
        }

        return cachedBuiltInOutputDeviceUID
    }

    /// 配置音频会话：初始化时缓存 Built-in Speaker UID。
    private func configureAudioSession() {
        // 预缓存内置扬声器 UID，便于后续静音时快速使用
        _ = findBuiltInOutputDeviceUID()
    }

    /// 根据静音状态更新每个 AVPlayer 的音频输出设备路由：
    /// - 静音时：将所有 AVPlayer 的音频强制路由到 Built-in Speaker（非蓝牙设备），
    ///   使 macOS 不会因本 App 的音频会话而自动连接蓝牙耳机。
    /// - 取消静音时：恢复为系统默认输出设备（`audioOutputDeviceUniqueID = nil`）。
    private func updateAudioSession() {
        guard hasActiveVideoWallpaper else { return }

        if isMuted {
            let builtInUID = findBuiltInOutputDeviceUID()
            for player in players.values {
                player.audioOutputDeviceUniqueID = builtInUID
            }
        } else {
            for player in players.values {
                player.audioOutputDeviceUniqueID = nil
            }
        }
    }

    /// 停用音频会话：恢复所有 AVPlayer 的音频输出为系统默认，清理缓存。
    private func deactivateAudioSession() {
        for player in players.values {
            player.audioOutputDeviceUniqueID = nil
        }
    }

    // MARK: - macOS 26+ Extension State Monitoring

    /// 监听 WallpaperExtension 的状态变化（通过 Darwin 通知 + 共享容器 JSON）
    /// 这里只表示锁屏镜像实例是否活跃，不影响桌面本地播放器生命周期。
    @available(macOS 26.0, *)
    private func observeExtensionStateChanges() {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
        // 1. 监听 Darwin 通知（扩展 post 的 stateChanged）
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let manager = Unmanaged<VideoWallpaperManager>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in
                    manager.checkExtensionState()
                }
            },
            "com.waifux.app.wallpaper.stateChanged" as CFString,
            nil,
            .deliverImmediately
        )

        // 2. 初始检查一次
        checkExtensionState()
    }

    /// 从共享容器读取扩展状态，判断锁屏镜像实例是否活跃。
    @available(macOS 26.0, *)
    private func checkExtensionState() {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.waifux.app"
        ) else { return }

        let stateURL = container.appendingPathComponent("waifux-wallpaper-state.json")
        guard let data = try? Data(contentsOf: stateURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let isActive = json["isActive"] as? Bool else {
            // 读失败不是 context 死亡的证据；不能把短暂不可读变成 false→true 重同步。
            return
        }

        let heartbeat = ProcessLiveness.heartbeat(fromJSON: json)
        // 只有 ESRCH 才是确定死亡；EPERM / 其它探测错误、无 PID legacy 均保守保留。
        // updatedAt 是状态更新时间而非周期心跳，健康且媒体不变时可长时间不更新。
        let ownerDefinitelyDead = heartbeat.pid.map(ProcessLiveness.isDefinitelyDead) ?? false
        guard WallpaperExtensionHostStatePolicy.isActive(
            reportedActive: isActive, ownerDefinitelyDead: ownerDefinitelyDead
        ) else {
            isLockScreenExtensionActive = false
            // 与旧逻辑一致：失活后再次激活同一视频时仍要补发一次延迟刷新通知。
            Self.lastCheckedExtensionVideoID = nil
            if !isActive, heartbeat.pid == nil {
                legacyExtensionWasInactive = true
            }
            // 不写 extension-owned JSON，避免旧死亡 PID 检查与新进程写 state 竞态。
            return
        }

        let previousExtensionOwner = extensionSyncOwner
        if let pid = heartbeat.pid, pid > 0 {
            if let birth = OwnedProcessIdentity.capture(pid) {
                extensionSyncOwner = "pid:\(pid):\(birth.startedSeconds):\(birth.startedMicroseconds)"
            } else if extensionObservedPID != pid {
                // libproc 可能因权限/过渡态暂不可读；同 PID 不应因此来回改变签名。
                extensionSyncOwner = "pid:\(pid)"
            }
            extensionObservedPID = pid
        } else {
            extensionObservedPID = nil
            extensionSyncOwner = "legacy"
            if legacyExtensionWasInactive {
                // 旧协议无 PID：明确释放后再 acquire 且尚未加载目标媒体，才准许补恢复。
                // 读失败/解锁都不改变代次；已报告目标媒体的假切换仍由签名去重。
                legacyExtensionRecovery = WallpaperExtensionHostStatePolicy.legacyRecovery(
                    previous: legacyExtensionRecovery, observedInactive: true,
                    reportsDesiredSources: extensionStateMatchesCurrentVideoSources(json)
                )
                legacyExtensionWasInactive = false
            }
        }

        // 扩展上报的渲染/切换错误落日志（按错误内容去重，避免同一错误刷屏）
        if isActive, let lastError = heartbeat.lastError, !lastError.isEmpty,
           Self.lastLoggedExtensionStateError != lastError {
            Self.lastLoggedExtensionStateError = lastError
            AppLogger.error(.wallpaper, "扩展上报错误", metadata: ["error": lastError])
        }

        let wasActive = isLockScreenExtensionActive
        isLockScreenExtensionActive = isActive
        if isActive && (!wasActive || previousExtensionOwner != extensionSyncOwner) {
            let replaced = previousExtensionOwner != extensionSyncOwner
            DispatchQueue.main.async {
                WallpaperTimeVariantScheduler.shared.extensionActivated(replaced: replaced)
            }
        }

        if !wasActive {
            print("[VideoWallpaperManager] Wallpaper extension context became active")
        }
        if isActive, let contexts = json["contexts"] as? [[String: Any]], !contexts.isEmpty {
            let activeDisplayIDs = Set(contexts.compactMap { ($0["displayID"] as? NSNumber)?.uint32Value }.filter { $0 > 0 })
            if !activeDisplayIDs.isEmpty {
                // 延迟到下一次主队列派发：checkExtensionState() 会在 VideoWallpaperManager.shared
                // 首次 init()（dispatch_once 锁内）同步调用，retireFallbackOverlaysForActiveExtension
                // 内部需要访问 VideoWallpaperManager.shared / WallpaperEngineXBridge.shared，
                // 同步调用会触发 libdispatch 递归锁死（SIGILL）。
                DispatchQueue.main.async {
                    StaticImageWallpaperOverlayManager.shared.retireFallbackOverlaysForActiveExtension(displayIDs: activeDisplayIDs)
                }
            }
        }
        // PID 换代不一定经过 inactive 通知。每次 active 观测都走纯签名门控，
        // 同进程同媒体不再反复清命令/重载，新 PID 和新媒体则立即同步。
        if hasActiveVideoWallpaper {
            syncAllDisplayVideosToExtension()
        }

        // 检测 videoID 变化（表示扩展已完成视频切换）
        // 延迟 3 秒再发一次 prefsChanged 通知，让扩展再次调用 updateSettingsViewModels()
        // 通知系统刷新壁纸设置，更新系统 UI 的壁纸颜色缓存
        let currentVideoID = json["currentVideoID"] as? String
        let previousVideoID = Self.lastCheckedExtensionVideoID
        Self.lastCheckedExtensionVideoID = currentVideoID

        if isActive, let newID = currentVideoID, newID != previousVideoID {
            print("[VideoWallpaperManager] 🎨 检测到扩展视频切换: \(previousVideoID ?? "nil") → \(newID)，延迟 3 秒通知系统刷新 UI")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, self.isLockScreenExtensionActive else { return }
                print("[VideoWallpaperManager] 🎨 发送延迟 prefsChanged 通知，触发系统刷新壁纸颜色")
                LockScreenWallpaperService.shared.notifyExtensionPrefsChanged()
            }
        }
    }

    /// 上次检查到的扩展 videoID，用于检测视频切换
    private static var lastCheckedExtensionVideoID: String?

    /// 上次落日志的扩展上报错误（按内容去重）
    private static var lastLoggedExtensionStateError: String?

    private var extensionSyncOwner = "legacy"
    private var extensionObservedPID: Int32?
    private var legacyExtensionRecovery: UInt64 = 0
    private var legacyExtensionWasInactive = false
    private var completedExtensionVideoSync: WallpaperExtensionHostStatePolicy.SyncSignature?
    private var inFlightExtensionVideoSync: WallpaperExtensionHostStatePolicy.SyncSignature?
    private var inFlightExtensionVideoSyncGeneration: UInt64?
    private var completedExtensionVideoSyncGeneration: UInt64?

    private func invalidateExtensionVideoSync() {
        if let generation = inFlightExtensionVideoSyncGeneration,
           WallpaperExtensionSocketServer.isCurrentGeneration(generation) {
            _ = WallpaperExtensionSocketServer.nextVideoSyncGeneration()
            WallpaperExtensionSocketServer.shared.clearVideoCommands()
        }
        completedExtensionVideoSync = nil
        completedExtensionVideoSyncGeneration = nil
        inFlightExtensionVideoSync = nil
        inFlightExtensionVideoSyncGeneration = nil
    }

    /// legacy 恢复只能靠明确的 release/acquire 与媒体回报，不能靠解锁或文件年龄。
    private func extensionStateMatchesCurrentVideoSources(_ json: [String: Any]) -> Bool {
        guard let contexts = json["contexts"] as? [[String: Any]], !contexts.isEmpty else { return false }
        let sources = NSScreen.screens.compactMap { screen -> (UInt32, String)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let url = assignedVideoURL(for: screen) else { return nil }
            let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
            let sourceID = "\(url.deletingPathExtension().lastPathComponent)-\(digest.prefix(12).map { String(format: "%02x", $0) }.joined())"
            return (number.uint32Value, sourceID)
        }
        return !sources.isEmpty && sources.allSatisfy { displayID, sourceID in
            contexts.contains {
                ($0["displayID"] as? NSNumber)?.uint32Value == displayID
                    && ($0["videoID"] as? String) == sourceID
            }
        }
    }

    /// 将所有显示器的当前视频源同步到锁屏扩展。
    /// 用户在系统设置中手动为每个显示器选择一次 WaifuX 实例后，
    /// 锁屏侧使用扩展本地解码播放当前桌面视频，不再依赖 App 逐帧推送。
    @available(macOS 26.0, *)
    private func syncAllDisplayVideosToExtension() {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
        guard WaifuXPreferences.shared.object(forKey: "dynamic_lock_screen_enabled") as? Bool ?? true,
              shouldPreserveLockScreenWallpaperSelection else {
            invalidateExtensionVideoSync()
            print("[VideoWallpaperManager] syncAllDisplayVideosToExtension: 动态锁屏未启用或系统未选择 WaifuX，跳过")
            return
        }
        var displayVideoPairs: [(displayID: UInt32, videoURL: URL)] = []

        for screen in NSScreen.screens {
            guard let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            guard let videoURL = assignedVideoURL(for: screen), FileManager.default.fileExists(atPath: videoURL.path) else {
                continue
            }
            displayVideoPairs.append((displayID: screenNumber.uint32Value, videoURL: videoURL))
        }

        // The legacy global URL is ambiguous with multiple displays. Use it
        // only for a single-screen installation that has no per-screen record.
        if displayVideoPairs.isEmpty, NSScreen.screens.count == 1,
           let globalURL = currentVideoURL,
           FileManager.default.fileExists(atPath: globalURL.path) {
            for screen in NSScreen.screens {
                guard let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    continue
                }
                displayVideoPairs.append((displayID: screenNumber.uint32Value, videoURL: globalURL))
            }
        }

        guard !displayVideoPairs.isEmpty else {
            invalidateExtensionVideoSync()
            print("[VideoWallpaperManager] syncAllDisplayVideosToExtension: 没有可同步的显示器视频源，跳过")
            return
        }

        let sources = Set(displayVideoPairs.map { pair in
            let url = pair.videoURL.standardizedFileURL
            let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
            return WallpaperExtensionHostStatePolicy.VideoSource(
                displayID: pair.displayID,
                path: url.path,
                fileSize: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
                modifiedAt: (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            )
        })
        let signature = WallpaperExtensionHostStatePolicy.SyncSignature(
            owner: extensionSyncOwner, legacyRecovery: legacyExtensionRecovery, sources: sources
        )
        if let generation = inFlightExtensionVideoSyncGeneration,
           !WallpaperExtensionSocketServer.isCurrentGeneration(generation) {
            inFlightExtensionVideoSync = nil
            inFlightExtensionVideoSyncGeneration = nil
        }
        if let generation = completedExtensionVideoSyncGeneration,
           !WallpaperExtensionSocketServer.isCurrentGeneration(generation) {
            completedExtensionVideoSync = nil
            completedExtensionVideoSyncGeneration = nil
        }
        guard WallpaperExtensionHostStatePolicy.shouldSync(
            signature, completed: completedExtensionVideoSync, inFlight: inFlightExtensionVideoSync
        ) else { return }
        inFlightExtensionVideoSync = signature

        print("[VideoWallpaperManager] syncAllDisplayVideosToExtension: 同步 \(displayVideoPairs.count) 个显示器自解码源到锁屏扩展")

        // 递增世代号并清空旧命令，防止前一次异步 Task 入队的过期命令被扩展执行
        let generation = WallpaperExtensionSocketServer.nextVideoSyncGeneration()
        inFlightExtensionVideoSyncGeneration = generation
        WallpaperExtensionSocketServer.shared.clearVideoCommands()

        // ⚠️ 关键时序修复：先不同步实例到 Socket（不同步也就不会发 prefsChanged 通知），
        // 等视频缓存+注册完成后，在 switchActiveInstancesToLocalDecode 末尾统一发通知。
        // 这样扩展收到通知时 localDecodeVideoLock 中已有视频路径，不会出现时序窗口。
        // 同步实例目录到 Socket（纯同步，不发送通知 — 避免在视频注册前就触发扩展的 prefsChanged）
        // 确保扩展调用 list_videos 时能立即拿到最新的显示器实例列表（即使视频还未部署到共享容器）
        LockScreenWallpaperService.shared.syncInstanceCatalogToSocketServer(notify: false)
        WallpaperExtensionSocketServer.shared.clearDisplayVideos()

        let grouped = Dictionary(grouping: displayVideoPairs, by: { $0.videoURL })
        // ⚠️ 必须串行 await 每个视频组，不能并行启动多个 Task：
        // switchActiveInstancesToLocalDecode 会写入共享 prefs 文件（cacheMirroringSource），
        // 并发写入会导致：1) prefs 文件互相覆盖，只剩最后一路；2) deployedVideoIDs 集合
        // 有 ABA 问题，可能误删另一路正在使用的视频文件。
        // 串行执行代价很小（每个调用主要耗时在 hard link + 通知，非视频解码），但能彻底消除竞态。
        Task { @MainActor [weak self] in
            guard let self else { return }
            var succeeded = true
            for (videoURL, pairs) in grouped {
                guard self.inFlightExtensionVideoSync == signature,
                      self.inFlightExtensionVideoSyncGeneration == generation,
                      WallpaperExtensionSocketServer.isCurrentGeneration(generation),
                      !Task.isCancelled else { succeeded = false; break }
                let videoID = videoURL.deletingPathExtension().lastPathComponent
                let displayIDs = pairs.map(\.displayID)
                let deployed = await LockScreenWallpaperService.shared.switchActiveInstancesToLocalDecode(
                    videoURL: videoURL,
                    videoID: videoID,
                    displayIDs: displayIDs,
                    generation: generation,
                    waitForReady: true
                )
                succeeded = succeeded && deployed
                print("[VideoWallpaperManager] 📺 请求锁屏自解码 display=\(displayIDs) video=\(videoID)")
            }
            // 新媒体/PID 已取代本任务时，旧任务不能清掉新任务的签名。
            guard self.inFlightExtensionVideoSync == signature,
                  WallpaperExtensionHostStatePolicy.ownsCompletion(
                    generation: generation, inFlightGeneration: self.inFlightExtensionVideoSyncGeneration
                  ) else { return }
            self.inFlightExtensionVideoSync = nil
            self.inFlightExtensionVideoSyncGeneration = nil
            if succeeded, WallpaperExtensionSocketServer.isCurrentGeneration(generation), !Task.isCancelled {
                self.completedExtensionVideoSync = signature
                self.completedExtensionVideoSyncGeneration = generation
            }
        }
    }

    /// 扩展已注册 IOSurface 时从 socket 侧反向触发同步。
    /// 这条路径不依赖扩展 state 文件，避免 state 写入缺失时 App 永远不启动 FramePusher。
    @available(macOS 26.0, *)
    func syncCurrentVideosToActiveLockScreenPipeline(reason: String) {
        guard BackgroundRuntimeRole.isHelper else { return }
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }

        guard hasActiveVideoWallpaper else {
            print("[VideoWallpaperManager] \(reason): 当前没有桌面视频源，暂不同步锁屏帧源")
            return
        }
        print("[VideoWallpaperManager] \(reason): 扩展管线就绪，主动同步锁屏帧源")
        syncAllDisplayVideosToExtension()
    }

    /// 锁屏镜像模式下的全局暂停/恢复切换（仅更新本地 isPaused 状态，prefs 由调用方写入）
    func toggleExtensionGlobalPause() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.extensionPause", [:]); return }

        isPaused.toggle()
    }

    /// 清除锁屏镜像活跃状态（供外部调用方在清空镜像帧源后调用）
    func clearExtensionState() {
        guard BackgroundRuntimeRole.isHelper else { return }

        isLockScreenExtensionActive = false
        invalidateExtensionVideoSync()
    }

    /// 解锁只重新观测，菜单资格由 isScreenLocked 闸门控制。
    /// 扩展的桌面 context 仍可能健康，宿主绝不替它回写 inactive。
    @available(macOS 26.0, *)
    private func reconcileExtensionStateAfterUnlock() {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
        checkExtensionState()
    }


    /// Enables or disables shared-decoder playback for multi-display sync.
    /// When enabled, all target screens attach the same AVQueuePlayer so they
    /// stay frame-aligned and only one decode pipeline is active.
    func setSharedDecoderPlaybackEnabled(
        _ enabled: Bool,
        sourceScreen: NSScreen? = nil
    ) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.sharedDecoder", ["enabled": enabled, "sourceScreen": sourceScreen]); return }

        guard usesSharedVideoDecoder != enabled else { return }
        let sourceVideoURL = sourceScreen.flatMap(videoURL(for:)) ?? currentVideoURL
        let sourcePosterURL = sourceScreen.flatMap(posterURL(for:)) ?? currentPosterURL
        guard let sourceVideoURL,
              FileManager.default.fileExists(atPath: sourceVideoURL.path) else {
            usesSharedVideoDecoder = enabled
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.applyVideoWallpaper(
                    from: sourceVideoURL,
                    posterURL: sourcePosterURL,
                    muted: self.isMuted,
                    targetScreen: nil,
                    animatedTransition: false,
                    usesSharedVideoDecoder: enabled
                )
            } catch {
                AppLogger.error(.wallpaper, "Failed to change shared video decoder mode", metadata: [
                    "enabled": enabled,
                    "error": error.localizedDescription,
                ])
            }
        }
    }

    /// Rebind a globally synchronized video to the current screen set after
    /// connect/disconnect. The original global apply can start on one display,
    /// where a shared decoder is unnecessary; when another display appears we
    /// must still rebuild as shared instead of returning early.
    func refreshSharedDecoderTargets() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.refreshShared", [:]); return }

        guard let currentVideoURL,
              FileManager.default.fileExists(atPath: currentVideoURL.path) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.applyVideoWallpaper(
                from: currentVideoURL,
                posterURL: currentPosterURL,
                muted: self.isMuted,
                targetScreens: NSScreen.screens,
                animatedTransition: false,
                usesSharedVideoDecoder: NSScreen.screens.count > 1,
                forceRebuild: true
            )
        }
    }

    func applyVideoWallpaper(
        from localFileURL: URL,
        posterURL: URL? = nil,
        muted: Bool = true,
        targetScreens: [NSScreen]?,
        animatedTransition: Bool = false,
        usesSharedVideoDecoder: Bool = false,
        forceRebuild: Bool = false,
        requestTransitionToken: WallpaperCrossTypeTransitionCoordinator.RequestToken? = nil
    ) async throws {
        if BackgroundRuntimeRole.isRemoteUI { _ = try await BackgroundRuntimeBridge.request("video.apply", ["url": localFileURL, "poster": posterURL, "muted": muted, "screens": targetScreens, "animated": animatedTransition, "shared": usesSharedVideoDecoder, "rebuild": forceRebuild]); return }
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }
        let applyScreens = targetScreens?.isEmpty == false ? targetScreens! : NSScreen.screens
        let transitionToken: WallpaperCrossTypeTransitionCoordinator.RequestToken
        if let requestTransitionToken {
            guard let subset = WallpaperCrossTypeTransitionCoordinator.shared.subset(
                requestTransitionToken, screens: applyScreens
            ) else { throw CancellationError() }
            transitionToken = subset
        } else {
            transitionToken = WallpaperCrossTypeTransitionCoordinator.shared.beginRequest(on: applyScreens)
        }

        if usesSharedVideoDecoder {
            try await applyVideoWallpaper(
                from: localFileURL,
                posterURL: posterURL,
                muted: muted,
                targetScreen: nil,
                animatedTransition: animatedTransition,
                usesSharedVideoDecoder: true,
                forceRebuild: forceRebuild,
                requestTransitionToken: transitionToken
            )
            return
        }
        if let screens = targetScreens, !screens.isEmpty {
            for screen in screens {
                try await applyVideoWallpaper(
                    from: localFileURL,
                    posterURL: posterURL,
                    muted: muted,
                    targetScreen: screen,
                    animatedTransition: animatedTransition,
                    usesSharedVideoDecoder: false,
                    forceRebuild: forceRebuild,
                    requestTransitionToken: transitionToken
                )
            }
        } else {
            try await applyVideoWallpaper(
                from: localFileURL,
                posterURL: posterURL,
                muted: muted,
                targetScreen: nil,
                animatedTransition: animatedTransition,
                usesSharedVideoDecoder: false,
                forceRebuild: forceRebuild,
                requestTransitionToken: transitionToken
            )
        }
    }

    func applyVideoWallpaper(
        from originalFileURL: URL,
        posterURL: URL? = nil,
        muted: Bool = true,
        targetScreen: NSScreen? = nil,
        animatedTransition: Bool = false,
        usesSharedVideoDecoder: Bool = false,
        forceRebuild: Bool = false,
        requestTransitionToken: WallpaperCrossTypeTransitionCoordinator.RequestToken? = nil
    ) async throws {
        if BackgroundRuntimeRole.isRemoteUI { _ = try await BackgroundRuntimeBridge.request("video.applySingle", ["url": originalFileURL, "poster": posterURL, "muted": muted, "screens": targetScreen.map { [$0] }, "animated": animatedTransition, "shared": usesSharedVideoDecoder, "rebuild": forceRebuild]); return }
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }

        AppLogger.error(.wallpaper, "applyVideoWallpaper 开始", metadata: [
            "video": originalFileURL.lastPathComponent,
            "targetScreen": targetScreen?.localizedName ?? "nil(全部)"
        ])
        // 可播性兜底：AVFoundation 打不开的本地视频（如 elst 计数损坏的 Workshop
        // 内容）先用内置 ffmpeg 转封装修复，再走后续交叉淡入/解码路径；正常文件
        // 仅多一次毫秒级资产探测。缓存与 LocalWallpaperApplyService.applyVideo 共用。
        let localFileURL = try await VideoRepairService.playableVideoURL(for: originalFileURL)
        // 只有「本屏已有可见的原生视频窗」的视频→视频切换才走同窗交叉淡入（淡入期窗口
        // 非不透明 + poster 落桌面读回后保持 15s，菜单栏照样能采样）。首次建窗、
        // Scene/Web/静态图 → 视频、外置渲染器仍走硬切 + 桌面采样窗口期。
        let requestedAnimatedTransition = animatedTransition
        let animatedTransition = requestedAnimatedTransition
            && canCrossfadeVideoInPlace(targetScreen: targetScreen, sharedDecoder: usesSharedVideoDecoder)
        AppLogger.error(.wallpaper, "[VideoTransition] 切换方式", metadata: [
            "video": localFileURL.lastPathComponent,
            "requested": requestedAnimatedTransition ? "1" : "0",
            "crossfade": animatedTransition ? "1" : "0"
        ])
        guard localFileURL.isFileURL else {
            throw NSError(domain: "VideoWallpaper", code: 1001, userInfo: [NSLocalizedDescriptionKey: t("动态壁纸必须使用本地视频文件。")])
        }

        guard FileManager.default.fileExists(atPath: localFileURL.path) else {
            throw NSError(domain: "VideoWallpaper", code: 1002, userInfo: [NSLocalizedDescriptionKey: t("视频文件不存在。")])
        }

        let samplingScreens = targetScreen.map { [$0] } ?? NSScreen.screens
        let samplingOwnership: WallpaperCrossTypeTransitionCoordinator.RequestToken
        if let requestTransitionToken {
            guard let subset = WallpaperCrossTypeTransitionCoordinator.shared.subset(
                requestTransitionToken, screens: samplingScreens
            ) else { throw CancellationError() }
            samplingOwnership = subset
        } else {
            samplingOwnership = WallpaperCrossTypeTransitionCoordinator.shared.beginRequest(on: samplingScreens)
        }
        for screen in targetScreen.map({ [$0] }) ?? NSScreen.screens {
            let id = screen.wallpaperScreenIdentifier
            lateSamplingPosterTasks.removeValue(forKey: id)?.cancel()
            lateSamplingPosterTokens.removeValue(forKey: id)
            if let generation = samplingOwnership.generationsByScreen[id] {
                videoSamplingOwnershipByScreen[id] = .init(generationsByScreen: [id: generation])
            }
        }

        if let targetScreen,
           animatedTransition,
           cacheDisplaySwitchIfNeeded(
               videoURL: localFileURL,
               posterURL: posterURL,
               muted: muted,
               targetScreen: targetScreen
           ) {
            return
        }

        if useExternalVideoRenderer {
            try await applyVideoWallpaperViaExternalRenderer(
                from: localFileURL,
                posterURL: posterURL,
                muted: muted,
                targetScreen: targetScreen,
                usesSharedVideoDecoder: usesSharedVideoDecoder,
                animatedTransition: animatedTransition,
                forceRebuild: forceRebuild,
                requestToken: samplingOwnership
            )
            return
        }

        // A newer apply supersedes a warming or committing global generation.
        // Restore any uncommitted source mapping before capturing the next state.
        if pendingGlobalTransitionPlayer != nil || globalTransitionResourceCleanup != nil {
            restoreGlobalTransitionSourceState()
            cancelPendingGlobalVideoTransition(reason: "supersededByNewApply")
        }

        let captureScreens: [NSScreen]
        if let targetScreen {
            captureScreens = [targetScreen]
        } else {
            captureScreens = NSScreen.screens
        }
        // 上一次交叉淡入的采样保持一律在新 apply 开头结束：硬切会拆窗不受影响，
        // 复用窗（early-return / 非动画替换）不会再经过 reveal 的不透明分支，必须在这里收口。
        for screen in captureScreens {
            if let entry = existingVideoWindowEntry(for: screen) {
                endVideoSamplingHold(screenID: entry.screenID)
            }
            videoSamplingHoldTokens.removeValue(forKey: screen.wallpaperScreenIdentifier)
        }
        // 先收敛贴在目标屏上、键已失配的旧窗口（睡眠唤醒重编号残留），
        // 否则 frame 兜底 miss 时 createWindow 会在同一块屏再建一层，
        // 形成双壁纸叠加，且后续按 screenID 的拆窗永远清不到它。
        reconcileMisKeyedVideoWindows(for: captureScreens)
        WallpaperEngineXBridge.shared.prepareForNonExternalWallpaperSwitch(
            on: captureScreens,
            reason: "applyVideoWallpaper"
        )
        DesktopWallpaperSyncManager.shared.captureOriginalSystemWallpaperIfNeeded(for: captureScreens)

        // Scene/Web/独立静态图 → 视频：
        // - 若关闭动态锁屏且有本地 poster 且开启系统壁纸同步，下面会先写静态底图并暴露桌面
        //   0.6s 供菜单栏采样，此时必须先停掉旧 Scene/Web 让桌面静态帧可见；
        // - 否则（例如开启了动态锁屏或无可用 poster）不存在前置桌面采样窗口期，必须保留旧
        //   Scene/Web/静态叠加到新视频首帧就绪后再交接，避免提前杀旧渲染器导致黑屏。
        let willPerformDesktopSamplingBeforeWindow = !animatedTransition
            && !shouldSkipStaticPosterForDynamicLockScreen
            && isSystemWallpaperSyncEnabled
            && (posterURL?.isFileURL == true)
        let preserveExternalUntilVideoReady = requestedAnimatedTransition
            && !willPerformDesktopSamplingBeforeWindow
        for screen in captureScreens {
            let screenID = screen.wallpaperScreenIdentifier
            let hasExternalRenderer = WallpaperEngineXBridge.shared.hasLivePresentation(on: screen)
            let hasStaticOverlay = StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen])
            if preserveExternalUntilVideoReady && (hasExternalRenderer || hasStaticOverlay) {
                pendingCrossTypeVideoScreenIDs.insert(screenID)
                if hasStaticOverlay {
                    StaticImageWallpaperOverlayManager.shared.keepPresentationFront(on: [screen])
                }
                if windows[screenID] != nil {
                    // 同屏仍有视频窗时也顶在前，避免新 Scene 窗抢到最前闪一帧。
                    keepNativeVideoPresentationFront(on: [screen])
                }
                continue
            }

            pendingCrossTypeVideoScreenIDs.remove(screenID)
            StaticImageWallpaperOverlayManager.shared.clearState(for: screen)
            if hasExternalRenderer {
                WallpaperEngineXBridge.shared.ensureStoppedForNonCLIWallpaper(for: screen)
            }
        }

        let playbackModeChanged = self.usesSharedVideoDecoder != usesSharedVideoDecoder
        let isNewVideo = currentVideoURL != localFileURL
        let activeScreenIDs = Set(windows.keys)
        let screenIDsNow = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let targetScreenID = targetScreen?.wallpaperScreenIdentifier
        let isSameVideoForTarget = targetScreen.flatMap { videoURL(for: $0) } == localFileURL
        let targetScreenAlreadyActive = targetScreenID.map { windows[$0] != nil && videoTargetScreenIDs.contains($0) } ?? true
        let targetDisplayConfigurationChanged = hasEffectiveTargetDisplayChange()
        // 不能只看 currentVideoURL：两屏先播不同文件时，全局 current 可能已是目标文件，
        // 但另一屏仍挂着旧 AVQueuePlayer（lsof 会看到两个 mp4，VTDecoder 也会残留）。
        // 只有「相关目标屏」全都已经是 localFileURL 才允许 early-return。
        let targetScreensAlreadyUniform: Bool = {
            let expected = localFileURL.standardizedFileURL
            if let targetScreen {
                return videoURL(for: targetScreen)?.standardizedFileURL == expected
            }
            // 全屏应用：当前所有视频目标屏 + 已有窗口屏都必须是同一文件。
            let candidateIDs = videoTargetScreenIDs.union(activeScreenIDs)
            guard !candidateIDs.isEmpty else { return false }
            for screen in NSScreen.screens where candidateIDs.contains(screen.wallpaperScreenIdentifier) {
                if videoURL(for: screen)?.standardizedFileURL != expected {
                    return false
                }
            }
            // 还要确认没有「地图已是目标文件、但 player 实际挂着别的 asset」的脏状态。
            for (screenID, player) in players where candidateIDs.contains(screenID) {
                if let assetURL = (player.currentItem?.asset as? AVURLAsset)?.url.standardizedFileURL,
                   assetURL != expected {
                    return false
                }
            }
            return true
        }()

        if !forceRebuild,
           !isNewVideo,
           currentVideoURL == localFileURL,
           !windows.isEmpty,
           targetScreensAlreadyUniform,
           (targetScreen == nil || (isSameVideoForTarget && targetScreenAlreadyActive)),
           activeScreenIDs == videoTargetScreenIDs,
           videoTargetScreenIDs.isSubset(of: screenIDsNow),
           !targetDisplayConfigurationChanged,
           !playbackModeChanged {
            print("[VideoWallpaperManager] Taking early-return path (reusing existing players). forceRebuild=\(forceRebuild), playbackModeChanged=\(playbackModeChanged)")
            // 已起播同一视频但每屏各有一路解码时，把多份 AVQueuePlayer 合并成一路。
            // 否则「再设一次同样壁纸」会 early-return，VTDecoderXPCService 仍是多份。
            let coalesced = coalesceDuplicateDecodersForSameVideos()
            if usesSharedVideoDecoder && !self.usesSharedVideoDecoder {
                self.usesSharedVideoDecoder = true
            }
            purgeOrphanedVideoPlayers(reason: coalesced ? "reuseExistingCoalesced" : "reuseExisting")
            synchronizeExistingWindowFramesToCurrentScreens()
            currentVideoURL = localFileURL
            playbackRate = storedPlaybackRate(for: localFileURL)
            setMuted(muted)
            if !isPaused {
                var seenPlayers = Set<ObjectIdentifier>()
                for (screenID, player) in players {
                    let id = ObjectIdentifier(player)
                    guard shouldPlayNativePlayer(player),
                          seenPlayers.insert(id).inserted else { continue }
                    if player.rate == 0 {
                        playWallpaperPlayer(player, screenID: screenID)
                    }
                }
            }
            DynamicWallpaperAutoPauseManager.shared.clearForegroundPauseForWallpaperSwitch()
            DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()

            // 即使复用已有播放器，也要同步锁屏镜像的 per-display 帧源。
            if #available(macOS 26.0, *) {
                LockScreenWallpaperService.shared.syncInstanceCatalogToSocketServer()
                syncAllDisplayVideosToExtension()
            }
            // 复用路径也要补齐静帧 map：上次 apply 时可能还没有 HD poster（调度器
            // 先起播再后台抽帧），后台生成完成后 cache 已有，再点一次/再调度到
            // 同一视频时需要把 poster 写进 map 并推系统桌面底图。
            for screen in captureScreens {
                if let existing = self.posterURL(for: screen), existing == posterURL || posterURL == nil {
                    DesktopWallpaperSyncManager.shared.registerWallpaperSet(existing, for: screen, videoPoster: existing)
                }
            }
            if let posterURL {
                if let targetScreen {
                    let existing = self.posterURL(for: targetScreen)
                    if existing?.standardizedFileURL != posterURL.standardizedFileURL {
                        updatePosterURL(posterURL, for: targetScreen, expectedVideoURL: localFileURL)
                    }
                } else {
                    for screen in NSScreen.screens {
                        let existing = self.posterURL(for: screen)
                        if existing?.standardizedFileURL != posterURL.standardizedFileURL {
                            updatePosterURL(posterURL, for: screen, expectedVideoURL: localFileURL)
                        }
                    }
                }
            }
            if let targetScreenID {
                scheduleDisplaySwitchStableRelease(screenID: targetScreenID, reason: coalesced ? "reuseExistingCoalesced" : "reuseExisting")
            }
            return
        }

        if let targetScreen,
           animatedTransition,
           windows[targetScreen.wallpaperScreenIdentifier] != nil,
           let previousVideoURL = videoURL(for: targetScreen) {
            screenTransitionSourceRollbacks[targetScreen.wallpaperScreenIdentifier] = ScreenTransitionSourceRollback(
                videoURL: previousVideoURL,
                posterURL: self.posterURL(for: targetScreen),
                fingerprint: targetScreen.wallpaperScreenFingerprint
            )
        } else if targetScreen == nil,
                  animatedTransition,
                  // 单屏全局切换不会开 shared decoder，同样需要旧画面回滚。
                  (usesSharedVideoDecoder || NSScreen.screens.count == 1),
                  !windows.isEmpty {
            globalTransitionSourceRollback = GlobalTransitionSourceRollback(
                currentVideoURL: currentVideoURL,
                currentPosterURL: currentPosterURL,
                videoURLByScreen: videoURLByScreen,
                videoURLByScreenFingerprint: videoURLByScreenFingerprint,
                posterURLByScreen: posterURLByScreen,
                posterURLByScreenFingerprint: posterURLByScreenFingerprint
            )
        }

        self.usesSharedVideoDecoder = usesSharedVideoDecoder

        if let targetScreen {
            videoTargetScreenIDs.insert(targetScreen.wallpaperScreenIdentifier)
            videoTargetScreenFingerprints.insert(targetScreen.wallpaperScreenFingerprint)
        } else {
            videoTargetScreenIDs = screenIDsNow
            videoTargetScreenFingerprints = Set(NSScreen.screens.map(\.wallpaperScreenFingerprint))
            videoURLByScreen.removeAll()
            videoURLByScreenFingerprint.removeAll()
        }

        discardOriginalWallpaperSnapshot()

        // 如果有预览图，设置为桌面壁纸（锁屏默认会沿用桌面 poster 作静态兜底）。
        // 动态锁屏启用时必须跳过；否则 setDesktopImageURLForAllSpaces 会覆盖用户选择的锁屏实例。
        // 系统桌面实际指向的是交替槽位副本，不是 posterURL 本身；读回必须比对这个副本。
        var writtenDesktopPosterURL: URL?
        if shouldSkipStaticPosterForDynamicLockScreen {
            print("[VideoWallpaperManager] 🔒 动态锁屏已启用，跳过设置静态桌面 poster")
        } else if let posterURL = posterURL {
            if animatedTransition {
                registerPendingPosterBackplate(
                    posterURL,
                    targetScreen: targetScreen
                )
                // 动画切换：等新视频起播/首帧就绪后再写系统底图，避免加载期
                // 系统墙纸刷新与 desktop-level 动态窗抢合成、拉长可见黑场。
                schedulePosterAsDesktopWallpaperAfterPlaybackSettles(
                    posterURL,
                    targetScreen: targetScreen,
                    expectedVideoURL: localFileURL
                )
            } else if posterURL.isFileURL {
                // 与直接设置静态图保持相同顺序：先提交系统桌面底图并发出
                // com.apple.desktop 刷新，再创建/显示 desktop-level 视频窗口。
                writtenDesktopPosterURL = applyPosterAsDesktopWallpaperSync(posterURL, targetScreen: targetScreen)
            } else {
                setPosterAsDesktopWallpaper(posterURL, targetScreen: targetScreen)
            }
        }

        currentVideoURL = localFileURL
        playbackRate = storedPlaybackRate(for: localFileURL)
        // 按屏幕记录 poster，防止多屏自动更换时互相覆盖
        if let targetScreen {
            let screenID = targetScreen.wallpaperScreenIdentifier
            resetVideoLetterboxState(for: screenID)
            resetFrameInterpolationState(for: screenID)
            posterURLByScreen[screenID] = posterURL
            posterURLByScreenFingerprint[targetScreen.wallpaperScreenFingerprint] = posterURL
            videoURLByScreen[screenID] = localFileURL
            videoURLByScreenFingerprint[targetScreen.wallpaperScreenFingerprint] = localFileURL
        } else {
            for screen in NSScreen.screens {
                let screenID = screen.wallpaperScreenIdentifier
                resetVideoLetterboxState(for: screenID)
                resetFrameInterpolationState(for: screenID)
                posterURLByScreen[screenID] = posterURL
                posterURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = posterURL
                videoURLByScreen[screenID] = localFileURL
                videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = localFileURL
            }
        }
        // 预热 poster 缓存：播完即换结束瞬间需要同步盖图，不能再走 URLSession。
        if let posterURL {
            _ = loadPosterImageSync(from: posterURL)
        }
        currentPosterURL = posterURL  // 兼容旧代码
        isMuted = muted

        // 桌面采样窗口期：先拆旧视频窗露出系统桌面（已写入新静态帧），
        // 等菜单栏 backdrop 完成采样，再创建新视频窗。
        // 与 Scene 交接的「静态图先显示→菜单栏采样→渲染器出现」同一策略。
        if !animatedTransition, let expectedURL = writtenDesktopPosterURL, isSystemWallpaperSyncEnabled,
           !shouldSkipStaticPosterForDynamicLockScreen {
            let desktopWaitStarted = Date()
            let readbackOK = await DesktopWallpaperSyncManager.shared.confirmed(expectedURL, on: captureScreens)
            guard WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(samplingOwnership),
                  !Task.isCancelled else { throw CancellationError() }
            let readbackMS = Int(Date().timeIntervalSince(desktopWaitStarted) * 1000)
            // 读回确认后再给菜单栏 backdrop 一个采样节拍（桌面已确认切换，
            // 实测静态壁纸懒采样约 1s 内完成，压到 0.6s 兼顾切换速度）。
            if readbackOK {
                // 等新图生效才露出系统桌面。读回失败时直接交给后续播放器切换。
                if targetScreen != nil {
                    for screen in captureScreens {
                        if let entry = existingVideoWindowEntry(for: screen) { teardownWindow(for: entry.screenID) }
                    }
                } else {
                    teardownAllWindows()
                }
                try await Task.sleep(nanoseconds: 600_000_000)
            }
            guard WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(samplingOwnership),
                  !Task.isCancelled else { throw CancellationError() }
            var transitionMeta: [String: Any] = [
                "video": localFileURL.lastPathComponent,
                "readbackOK": readbackOK ? "1" : "0",
                "readbackMS": String(readbackMS),
                "totalMS": String(Int(Date().timeIntervalSince(desktopWaitStarted) * 1000))
            ]
            if !readbackOK {
                transitionMeta["expectedDesktop"] = expectedURL.path
                transitionMeta["actualDesktop"] = captureScreens.map { screen in
                    let actual = NSWorkspace.shared.desktopImageURL(for: screen)?
                        .resolvingSymlinksInPath().standardizedFileURL.path ?? "nil"
                    return "\(screen.wallpaperScreenIdentifier)=\(actual)"
                }.joined(separator: ",")
            }
            AppLogger.error(.wallpaper, "[VideoTransition] 旧窗已拆，桌面采样等待完成", metadata: transitionMeta)
        }

        // 直接沿用调用方传入的 NSScreen，避免再按 screenID 反查失败时
        // 误走 targetScreen == nil 分支、teardown 所有视频窗（副屏会表现为“软件壁纸退出”）。
        guard WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(samplingOwnership) else {
            throw GlobalWallpaperSyncCoordinator.WallpaperApplySupersededError(
                screenIDs: Set(captureScreens.map(\.wallpaperScreenIdentifier)),
                requestToken: samplingOwnership
            )
        }
        try rebuildWindows(
            targetScreen: targetScreen,
            animatedTransition: animatedTransition
        )
        // 切换后扫掉 layer/过渡层仍挂着的旧 player，避免 VTDecoder 随每次设置累积。
        purgeOrphanedVideoPlayers(reason: "afterRebuild")
        updateAudioSession()
        syncCurrentVideoURL()
        persistState()
        wallpaperChangeCount &+= 1
        DynamicWallpaperAutoPauseManager.shared.clearForegroundPauseForWallpaperSwitch()
        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()

        // 同步到锁屏镜像实例（macOS 26+）
        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.syncInstanceCatalogToSocketServer()
            syncAllDisplayVideosToExtension()
        }
    }

    // MARK: - 子进程渲染路径

    private func canReuseExternalVideoWallpaper(
        _ localFileURL: URL,
        on screens: [NSScreen],
        targetScreen: NSScreen?,
        usesSharedVideoDecoder: Bool
    ) -> Bool {
            guard externalRenderingActive,
              externalRenderer.isRunning,
              self.usesSharedVideoDecoder == usesSharedVideoDecoder,
              externalPendingCommitScreenIDs.isDisjoint(
                  with: screens.map(\.wallpaperScreenIdentifier)
              ),
              lastAppliedScreenConfigurations
                  == currentTargetScreenConfigurations() else {
            return false
        }

        let expectedSource = localFileURL.standardizedFileURL
        let screenIDs = Set(screens.map(\.wallpaperScreenIdentifier))
        if targetScreen == nil {
            let liveTargetIDs = Set(
                externalTargetScreens().map(\.wallpaperScreenIdentifier)
            )
            guard liveTargetIDs == screenIDs,
                  screenIDs.isSubset(of: externalLiveVideoScreenIDs) else {
                return false
            }
        }

        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            guard assignedVideoURL(for: screen)?.standardizedFileURL
                    == expectedSource,
                  externalLiveVideoScreenIDs.contains(screenID),
                  externalRequestIDByScreenID[screenID] != nil else {
                return false
            }
            let desiredPlaybackURL = resolvedExternalPlaybackURL(
                for: localFileURL,
                screen: screen
            ).standardizedFileURL
            let currentPlaybackURL = (
                frameInterpolatedPlaybackURLByScreen[screenID]
                    ?? assignedVideoURL(for: screen)
            )?.standardizedFileURL
            guard currentPlaybackURL == desiredPlaybackURL else {
                return false
            }
        }
        return true
    }

    private func reuseExternalVideoWallpaper(
        _ localFileURL: URL,
        posterURL: URL?,
        muted: Bool,
        on screens: [NSScreen],
        targetScreen: NSScreen?,
        usesSharedVideoDecoder: Bool
    ) {
        self.usesSharedVideoDecoder = usesSharedVideoDecoder
        currentVideoURL = localFileURL
        playbackRate = storedPlaybackRate(for: localFileURL)
        setMuted(muted)

        if !isPaused {
            if targetScreen == nil {
                externalRenderer.sendCommandFireAndForget(.resume(screen: nil))
                externalPausedScreenIDs.subtract(
                    screens.map(\.wallpaperScreenIdentifier)
                )
            }

            for screen in screens {
                let screenID = screen.wallpaperScreenIdentifier
                if targetScreen != nil, let screenIndex = externalScreenIndex(for: screen) {
                    externalRenderer.sendCommandFireAndForget(.resume(screen: screenIndex))
                    externalPausedScreenIDs.remove(screenID)
                }
                hidePosterImage(for: screenID)
            }
        }

        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            if isPaused {
                showPosterImage(for: screenID)
            }
            if let posterURL,
               self.posterURL(for: screen)?.standardizedFileURL
                    != posterURL.standardizedFileURL {
                updatePosterURL(
                    posterURL,
                    for: screen,
                    expectedVideoURL: localFileURL
                )
            } else if let existing = self.posterURL(for: screen) {
                DesktopWallpaperSyncManager.shared.registerWallpaperSet(existing, for: screen, videoPoster: existing)
            }
            applyCropToScreen(screen)
            prepareExternalFrameInterpolation(
                screenID: screenID,
                screen: screen,
                videoURL: localFileURL
            )
        }

        if let posterURL {
            currentPosterURL = posterURL
        }
        lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
        persistState()
        DynamicWallpaperAutoPauseManager.shared
            .clearForegroundPauseForWallpaperSwitch()
        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()

        if let targetScreen {
            scheduleDisplaySwitchStableRelease(
                screenID: targetScreen.wallpaperScreenIdentifier,
                reason: "reuseExternalVideo"
            )
        }
        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.syncInstanceCatalogToSocketServer()
            syncAllDisplayVideosToExtension()
        }
        AppLogger.info(.wallpaper, "复用现有 external video 播放管线", metadata: [
            "video": localFileURL.lastPathComponent,
            "screens": screens.map(\.wallpaperScreenIdentifier)
                .sorted()
                .joined(separator: ",")
        ])

        // 播完即换：复用路径同样为下一次切换预暖解码管线
        prewarmNextOnEndWallpaperForExternalRenderer()
    }

    /// 通过 wallpaper-video-renderer 子进程设置视频壁纸。
    /// 主进程只保留状态、系统 poster 和布局计算；可见窗口及 AVPlayer
    /// 全部由子进程持有。
    private func applyVideoWallpaperViaExternalRenderer(
        from localFileURL: URL,
        posterURL: URL?,
        muted: Bool,
        targetScreen: NSScreen?,
        usesSharedVideoDecoder: Bool,
        animatedTransition: Bool,
        forceRebuild: Bool,
        requestToken: WallpaperCrossTypeTransitionCoordinator.RequestToken? = nil
    ) async throws {
        let screens = targetScreen.map { [$0] } ?? NSScreen.screens
        let token = requestToken ?? WallpaperCrossTypeTransitionCoordinator.shared.beginRequest(on: screens)
        try await withExternalRendererTransaction {
            guard WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(token) else { throw CancellationError() }
            try await self.applyVideoWallpaperViaExternalRendererLocked(
                from: localFileURL,
                posterURL: posterURL,
                muted: muted,
                targetScreen: targetScreen,
                usesSharedVideoDecoder: usesSharedVideoDecoder,
                animatedTransition: animatedTransition,
                forceRebuild: forceRebuild,
                requestToken: token
            )
        }
    }

    private func applyVideoWallpaperViaExternalRendererLocked(
        from localFileURL: URL,
        posterURL: URL?,
        muted: Bool,
        targetScreen: NSScreen?,
        usesSharedVideoDecoder: Bool,
        animatedTransition: Bool,
        forceRebuild: Bool,
        requestToken: WallpaperCrossTypeTransitionCoordinator.RequestToken
    ) async throws {
        AppLogger.info(.wallpaper, "applyVideoWallpaperViaExternalRenderer", metadata: [
            "video": localFileURL.lastPathComponent,
            "targetScreen": targetScreen?.localizedName ?? "nil(全部)"
        ])
        // Drop any queued pause/resume first. Waiting for an in-flight pause
        // after the user already asked for the next wallpaper is what let the
        // old pause land on the incoming player.
        invalidateExternalPlaybackControl(reason: "applyVideoWallpaper")
        await waitForExternalPlaybackControl()
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }

        let captureScreens: [NSScreen] = {
            if let targetScreen {
                return [targetScreen]
            }
            return NSScreen.screensOrderedForDisplay
        }()
        guard !captureScreens.isEmpty else {
            throw NSError(
                domain: "VideoWallpaper",
                code: 2002,
                userInfo: [NSLocalizedDescriptionKey: t("没有可用的显示器来承载视频壁纸")]
            )
        }

        if !forceRebuild,
           canReuseExternalVideoWallpaper(
               localFileURL,
               on: captureScreens,
               targetScreen: targetScreen,
               usesSharedVideoDecoder: usesSharedVideoDecoder
           ) {
            reuseExternalVideoWallpaper(
                localFileURL,
                posterURL: posterURL,
                muted: muted,
                on: captureScreens,
                targetScreen: targetScreen,
                usesSharedVideoDecoder: usesSharedVideoDecoder
            )
            return
        }

        // Scene/Web and static overlays stay alive until the child renderer
        // reports a real first drawable. This snapshot is captured before any
        // external state is changed.
        let oldExternalScreens = captureScreens.filter { screen in
            WallpaperEngineXBridge.shared.hasLivePresentation(on: screen)
                || WallpaperEngineXBridge.shared.isManaging(screen: screen)
                || StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen])
        }
        let oldVideoScreens = captureScreens.filter {
            externalLiveVideoScreenIDs.contains($0.wallpaperScreenIdentifier)
        }
        // Any visible video replacement is staged, even when the caller does
        // not request animation. A zero-duration commit still preserves the
        // old player until every replacement layer has a drawable and gives
        // synchronous/timeout failures a real rollback path.
        let deferredVideoScreens = oldVideoScreens
        let externalRollback = ExternalTransitionSourceRollback(
            currentVideoURL: currentVideoURL,
            currentPosterURL: currentPosterURL,
            isMuted: isMuted,
            isPaused: isPaused,
            usesSharedVideoDecoder: self.usesSharedVideoDecoder,
            externalRenderingActive: externalRenderingActive,
            videoURLByScreen: videoURLByScreen,
            videoURLByScreenFingerprint: videoURLByScreenFingerprint,
            posterURLByScreen: posterURLByScreen,
            posterURLByScreenFingerprint: posterURLByScreenFingerprint,
            videoTargetScreenIDs: videoTargetScreenIDs,
            videoTargetScreenFingerprints: videoTargetScreenFingerprints,
            externalPausedScreenIDs: externalPausedScreenIDs,
            externalRequestIDByScreenID: externalRequestIDByScreenID,
            externalPresentedScreenIDs: externalPresentedScreenIDs,
            externalOwnedScreenIDs: externalOwnedScreenIDs,
            externalFirstFrameReadyScreenIDs: externalFirstFrameReadyScreenIDs,
            externalPendingCommitScreenIDs: externalPendingCommitScreenIDs,
            externalCropRevisionByScreenID: externalCropRevisionByScreenID,
            videoSizes: videoSizes,
            videoLetterboxContentCrops: videoLetterboxContentCrops,
            frameInterpolationDecisionsByScreen: frameInterpolationDecisionsByScreen,
            frameInterpolatedPlaybackURLByScreen: frameInterpolatedPlaybackURLByScreen
        )
        externalTransitionGeneration &+= 1
        let transitionGeneration = externalTransitionGeneration
        externalPendingCommitScreenIDs.formUnion(
            oldExternalScreens.map(\.wallpaperScreenIdentifier)
        )
        externalPendingCommitScreenIDs.formUnion(
            deferredVideoScreens.map(\.wallpaperScreenIdentifier)
        )
        externalFirstFrameReadyScreenIDs.subtract(
            captureScreens.map(\.wallpaperScreenIdentifier)
        )

        // 确保子进程已启动
        if !externalRenderer.isRunning {
            guard await externalRenderer.startDaemon() else {
                restoreExternalTransitionSourceState(externalRollback)
                releaseExternalDisplaySwitchGate(
                    for: captureScreens,
                    reason: "externalRendererLaunchFailed"
                )
                throw NSError(domain: "VideoWallpaper", code: 2001,
                              userInfo: [NSLocalizedDescriptionKey: t("视频渲染子进程启动失败")])
            }
        } else {
            // Setting a new video normally reuses the healthy daemon, so the
            // launch path is not entered. Reconcile here as well: an older
            // child from a raced stop/restart can otherwise keep rendering
            // the previous wallpaper underneath the current one.
            await externalRenderer.reconcileChildRenderers()
        }

        guard WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestToken),
              !Task.isCancelled, !isTerminating else { throw CancellationError() }
        // 停掉主进程内可能残留的旧视频窗口（从旧路径切换过来的场景）。
        teardownAllWindows(preserveDisplaySwitchGate: true)

        // 清理 Scene/Web 渲染器（与原 applyVideoWallpaper 一致）
        WallpaperEngineXBridge.shared.prepareForNonExternalWallpaperSwitch(
            on: captureScreens,
            reason: "applyVideoWallpaperViaExternalRenderer"
        )
        DesktopWallpaperSyncManager.shared.captureOriginalSystemWallpaperIfNeeded(for: captureScreens)

        // 不要在视频 -> 视频切换前 stop all。renderer 会按屏复用现有桌面窗口，
        // 先冻结旧帧，再替换 AVPlayer，直到新首帧就绪才揭开；提前 stop 会把
        // 这条无黑闪交接路径完全绕掉。显示器拓扑变化由专门的 reconfigure 路径清理。

        // 更新状态。用户点过「暂停动态壁纸」后，换片必须继续暂停，
        // 直到状态栏恢复。这里只清本轮 set 目标屏的瞬时暂停记账，
        // 不把全局/手动暂停冲掉。
        isMuted = muted
        let keepPaused = userRequestedPause
        let keepPausedScreenIDs = keepPaused ? externalPausedScreenIDs : []
        self.usesSharedVideoDecoder = usesSharedVideoDecoder
        externalRenderingActive = true
        resetExternalWakeRecoveryTracking(suspended: isScreenLocked)
        deactivateAudioSession()
        invalidateExternalPlaybackControl(reason: "applyVideoWallpaper")
        externalFallbackAttemptedScreenIDs.removeAll()

        if targetScreen == nil {
            videoURLByScreen.removeAll()
            videoURLByScreenFingerprint.removeAll()
            posterURLByScreen.removeAll()
            posterURLByScreenFingerprint.removeAll()
        }

        // 为每个目标屏发送 set 命令。
        // 主进程与 standalone renderer 必须共享同一套稳定顺序；不能直接
        // 使用 NSScreen.screens，因为睡眠/重连和不同进程的 AppKit 主屏判定
        // 都可能让原始枚举顺序发生变化。
        let requestID = UUID().uuidString
        let hdrMetadataEnabled = WaifuXPreferences.shared.object(forKey: "hdr_enabled") as? Bool ?? false
        var failedScreens: [String] = []
        var didRecycleRendererDuringApply = false
        for screen in captureScreens {
            var screenIndex = externalScreenIndex(for: screen)
            if screenIndex == nil {
                // 显示器热插拔过渡期稳定身份可能短暂不可解析：等一拍再试
                try? await Task.sleep(nanoseconds: 300_000_000)
                screenIndex = externalScreenIndex(for: screen)
            }
            guard let screenIndex else {
                failedScreens.append(screen.wallpaperScreenIdentifier)
                continue
            }

            let screenID = screen.wallpaperScreenIdentifier
            externalRequestIDByScreenID[screenID] = requestID
            resetVideoLetterboxState(for: screenID)
            resetFrameInterpolationState(for: screenID)
            videoSizes.removeValue(forKey: screenID)
            if !keepPaused {
                externalPausedScreenIDs.remove(screenID)
            }
            let playbackURL = resolvedExternalPlaybackURL(for: localFileURL, screen: screen)
            if playbackURL.standardizedFileURL != localFileURL.standardizedFileURL {
                frameInterpolatedPlaybackURLByScreen[screenID] = playbackURL
            }

            // 先更新视频映射，再更新 poster。否则 updatePosterURL 的
            // expectedVideoURL 校验会看到旧视频并拒绝新 poster。
            videoURLByScreen[screenID] = localFileURL
            videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = localFileURL
            if let posterURL {
                posterURLByScreen[screenID] = posterURL
                posterURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = posterURL
                _ = loadPosterImageSync(from: posterURL)
            } else {
                posterURLByScreen.removeValue(forKey: screenID)
                posterURLByScreenFingerprint.removeValue(forKey: screen.wallpaperScreenFingerprint)
            }

            // 检查是否为"播完即换"模式
            let schedulerConfig = WallpaperSchedulerService.shared.config.resolvedDisplayConfig(for: screenID)
            let isOnEndMode = schedulerConfig.isEnabled && schedulerConfig.isOnEndMode

            let cmd = VideoRendererProcessController.Command.set(
                screen: screenIndex,
                screenID: screenID,
                requestID: requestID,
                path: playbackURL.path,
                posterPath: posterURL?.isFileURL == true ? posterURL?.path : nil,
                frame: screen.frame,
                muted: muted,
                volume: volume(for: screen),
                looping: !isOnEndMode,
                shared: usesSharedVideoDecoder,
                forceNewPipeline: false,
                hdrMetadataEnabled: hdrMetadataEnabled,
                deferredPresentation: oldExternalScreens.contains(where: {
                    $0.wallpaperScreenIdentifier == screenID
                }) || deferredVideoScreens.contains(where: {
                    $0.wallpaperScreenIdentifier == screenID
                }),
                transitionDuration: animatedTransition ? automaticSwitchTransitionDuration : 0,
                globalPaused: keepPaused,
                screenPaused: keepPaused || keepPausedScreenIDs.contains(screenID),
                globalDisplaySyncEnabled: WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled,
                rate: playbackRate(for: localFileURL)
            )
            var response = await externalRenderer.sendCommand(
                cmd,
                screen: screenIndex,
                timeout: Self.externalRendererSetCommandTimeout
            )
            if response?.hasPrefix("OK") != true,
               response != "ERROR: stale display topology" {
                // 自愈重试：daemon「活而不答」是 set 超时的主因。健康探测失败
                // → 换代重启后重试；探测正常 → 视为瞬时竞态直接重试一次。
                // 两条路都失败才走失败路径（文件确缺等真错误）。
                if await externalRenderer.isDaemonResponsive() != true {
                    if await forceRecycleExternalRenderer(reason: "setUnresponsive") {
                        didRecycleRendererDuringApply = true
                        response = await externalRenderer.sendCommand(
                            cmd,
                            screen: screenIndex,
                            timeout: Self.externalRendererSetCommandTimeout
                        )
                    }
                } else {
                    response = await externalRenderer.sendCommand(
                        cmd,
                        screen: screenIndex,
                        timeout: Self.externalRendererSetCommandTimeout
                    )
                }
            }
            if response?.hasPrefix("OK") != true {
                AppLogger.error(.wallpaper, "子进程 set 命令失败", metadata: [
                    "screenID": screenID,
                    "screenIndex": screenIndex,
                    "response": response ?? "nil",
                    "requestID": requestID,
                    "targetScreens": captureScreens.map(\.wallpaperScreenIdentifier)
                        .joined(separator: ",")
                ])
                if externalRequestIDByScreenID[screenID] == requestID {
                    externalRequestIDByScreenID.removeValue(forKey: screenID)
                }
                failedScreens.append(screenID)
                continue
            }
            syncExternalPosterPath(for: screen, posterURL: posterURL)
            rememberExternalOwnedScreen(screen)

            // Crop after the incoming video size is known. Applying it immediately
            // would reshape the outgoing freeze frame to the new clip's geometry
            // and flash black letterbox during an A→B handoff.
            if !deferredVideoScreens.contains(where: {
                $0.wallpaperScreenIdentifier == screenID
            }) {
                applyCropToScreen(screen)
            }
            scheduleVideoLetterboxAnalysis(screenID: screenID, videoURL: playbackURL)
            prepareExternalFrameInterpolation(
                screenID: screenID,
                screen: screen,
                videoURL: localFileURL
            )

            // 供 crop/letterbox 使用真实视频尺寸；首帧路径不依赖这个异步结果。
            Task { [weak self, videoURL = playbackURL, screenID, requestID] in
                let asset = AVURLAsset(url: videoURL)
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let size = await Self.orientedPixelSize(of: track) else { return }
                await MainActor.run {
                    guard let self,
                          self.externalRenderingActive,
                          self.externalRequestIDByScreenID[screenID] == requestID,
                          (
                              self.frameInterpolatedPlaybackURLByScreen[screenID]
                                  ?? self.videoURLByScreen[screenID]
                          )?.standardizedFileURL == videoURL.standardizedFileURL else {
                        return
                    }
                    self.videoSizes[screenID] = size
                    if !self.externalPendingCommitScreenIDs.contains(screenID),
                       let currentScreen = self.externalScreen(for: screenIndex) {
                        self.applyCropToScreen(currentScreen)
                    }
                }
            }
        }

        guard failedScreens.isEmpty else {
            AppLogger.error(.wallpaper, "外部视频至少一块屏幕设置失败", metadata: [
                "screens": failedScreens.sorted().joined(separator: ",")
            ])
            await rollbackExternalVideoTransaction(
                requestID: requestID,
                rollback: externalRollback,
                targetScreens: captureScreens,
                preservedVideoScreens: deferredVideoScreens,
                reason: "setCommandFailed"
            )
            throw NSError(
                domain: "VideoWallpaper",
                code: 2003,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        LocalizationService.shared.t("视频渲染子进程无法为所有目标显示器建立播放管线")
                ]
            )
        }

        guard !Task.isCancelled, !isTerminating,
              WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestToken) else { throw CancellationError() }
        if !shouldSkipStaticPosterForDynamicLockScreen, let posterURL {
            for screen in captureScreens {
                if animatedTransition {
                    registerPendingPosterBackplate(
                        posterURL,
                        targetScreen: screen
                    )
                    schedulePosterAsDesktopWallpaperAfterPlaybackSettles(
                        posterURL,
                        targetScreen: screen,
                        expectedVideoURL: localFileURL
                    )
                } else if posterURL.isFileURL {
                    applyPosterAsDesktopWallpaperSync(posterURL, targetScreen: screen)
                } else {
                    setPosterAsDesktopWallpaper(posterURL, targetScreen: screen)
                }
            }
        }

        let grainEnabled = ArcBackgroundSettings.shared.grainTextureEnabled
        let grainIntensity = grainEnabled
            ? ArcBackgroundSettings.shared.grainIntensity
            : 0
        externalRenderer.sendCommandFireAndForget(
            .setGrainOverlay(screen: nil, intensity: grainIntensity)
        )

        // 更新持久化状态
        if targetScreen == nil {
            videoTargetScreenIDs = Set(captureScreens.map(\.wallpaperScreenIdentifier))
            videoTargetScreenFingerprints = Set(captureScreens.map(\.wallpaperScreenFingerprint))
        } else {
            videoTargetScreenIDs.formUnion(captureScreens.map(\.wallpaperScreenIdentifier))
            videoTargetScreenFingerprints.formUnion(captureScreens.map(\.wallpaperScreenFingerprint))
        }
        currentVideoURL = localFileURL
        playbackRate = storedPlaybackRate(for: localFileURL)
        currentPosterURL = posterURL
        wallpaperChangeCount &+= 1
        discardOriginalWallpaperSnapshot()
        lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
        persistState()
        syncCurrentVideoURL()
        DynamicWallpaperAutoPauseManager.shared.clearForegroundPauseForWallpaperSwitch()
        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()

        if !oldExternalScreens.isEmpty || !deferredVideoScreens.isEmpty {
            scheduleExternalTransitionCommit(
                crossTypeScreens: oldExternalScreens,
                videoReplacementScreens: deferredVideoScreens,
                allTargetScreens: captureScreens,
                generation: transitionGeneration,
                requestID: requestID,
                rollback: externalRollback,
                animated: animatedTransition,
                requestToken: requestToken
            )
        }

        if didRecycleRendererDuringApply {
            // 换代重启会连带丢失未包含在本批 target 内的其他屏播放窗口；
            // 延迟重建它们（等本批 commit 流程先走完）。
            let coveredIDs = Set(captureScreens.map(\.wallpaperScreenIdentifier))
            let hasUncovered = externalTargetScreens().contains {
                !coveredIDs.contains($0.wallpaperScreenIdentifier)
            }
            if hasUncovered {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    Task { @MainActor [weak self] in
                        await self?.reconfigureExternalRendererForCurrentScreens(
                            reason: "postRecycleRebuild",
                            clearExistingRendererState: false
                        )
                    }
                }
            }
        }

        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.syncInstanceCatalogToSocketServer()
            syncAllDisplayVideosToExtension()
        }

        // 播完即换：为下一次切换预暖下一条视频的解码管线
        prewarmNextOnEndWallpaperForExternalRenderer()

        AppLogger.info(.wallpaper, "applyVideoWallpaperViaExternalRenderer 完成")
    }

    /// `set` only confirms player/window creation. A mixed multi-display
    /// transaction can contain both video replacements and Scene/Web/static
    /// handoffs, so all pending screens must become drawable before either side
    /// is committed. This keeps a global switch atomic across renderer types.
    private func scheduleExternalTransitionCommit(
        crossTypeScreens: [NSScreen],
        videoReplacementScreens: [NSScreen],
        allTargetScreens: [NSScreen],
        generation: UInt64,
        requestID: String,
        rollback: ExternalTransitionSourceRollback,
        animated: Bool,
        requestToken: WallpaperCrossTypeTransitionCoordinator.RequestToken
    ) {
        let uniqueCrossTypeScreens = uniqueScreens(crossTypeScreens)
        let uniqueVideoScreens = uniqueScreens(videoReplacementScreens)
        let pendingScreens = uniqueScreens(uniqueCrossTypeScreens + uniqueVideoScreens)
        guard !pendingScreens.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.waitForExternalPresentationReady(
                    on: pendingScreens,
                    generation: generation,
                    timeout: uniqueVideoScreens.isEmpty ? 12 : 30
                )
                guard self.externalTransitionGeneration == generation,
                      WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestToken) else { return }

                if !uniqueVideoScreens.isEmpty {
                    let response = await self.externalRenderer.sendCommand(
                        .commitTransition(requestID: requestID),
                        screen: nil,
                        timeout: 2.0
                    )
                    guard response?.hasPrefix("OK") == true else {
                        throw NSError(
                            domain: "VideoWallpaper",
                            code: 2007,
                            userInfo: [NSLocalizedDescriptionKey: t("视频交叉淡入提交失败")]
                        )
                    }
                }

                if !uniqueCrossTypeScreens.isEmpty {
                    await self.finishCrossTypeVideoHandoff(on: uniqueCrossTypeScreens, requestToken: requestToken)
                }

                guard self.externalTransitionGeneration == generation,
                      WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestToken) else { return }
                for screen in pendingScreens {
                    let screenID = screen.wallpaperScreenIdentifier
                    self.externalPendingCommitScreenIDs.remove(screenID)
                    // 播完即换结束时 renderer 已盖 poster；pendingCommit 期间
                    // firstFrameReady 会跳过 hidePoster，commit 成功后这里必须
                    // 补发一次，否则新视频被 poster 永久遮挡（与子进程 commit
                    // 回调互为双保险）。
                    if !self.externalIsPaused(screenID: screenID) {
                        self.hidePosterImage(for: screenID)
                    }
                    if let liveScreen = self.externalScreen(
                        for: self.externalScreenIndex(for: screen) ?? -1,
                        stableScreenID: screenID
                    ) {
                        self.applyCropToScreen(liveScreen)
                    }
                    self.scheduleDisplaySwitchStableRelease(
                        screenID: screenID,
                        reason: "externalTransitionCommitted"
                    )
                }
            } catch {
                guard self.externalTransitionGeneration == generation,
                      WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(requestToken) else { return }
                // Scene/Web 已经让位给视频 apply。首帧超时也不能把旧 Scene
                // 留在桌面上盖住 0.02 的预热视频窗。
                if !uniqueCrossTypeScreens.isEmpty {
                    AppLogger.error(.wallpaper, "跨类型视频交接超时，仍揭开视频并拆掉旧 Scene/Web", metadata: [
                        "requestID": requestID,
                        "error": error.localizedDescription
                    ])
                    if !uniqueVideoScreens.isEmpty {
                        _ = await self.externalRenderer.sendCommand(
                            .commitTransition(requestID: requestID),
                            screen: nil,
                            timeout: 2.0
                        )
                    }
                    await self.finishCrossTypeVideoHandoff(on: uniqueCrossTypeScreens, requestToken: requestToken)
                    for screen in pendingScreens {
                        self.externalPendingCommitScreenIDs.remove(
                            screen.wallpaperScreenIdentifier
                        )
                    }
                    return
                }
                // daemon 活而不答时 rollback 的 IPC 命令全部无效（旧内容已随
                // 死 daemon 消失）：直接换代重启并按最新状态重建，跳过回滚。
                if await self.externalRenderer.isDaemonResponsive() != true {
                    AppLogger.error(.wallpaper, "外部视频事务失败且 renderer 无响应，换代重建", metadata: [
                        "requestID": requestID,
                        "error": error.localizedDescription
                    ])
                    if await self.forceRecycleExternalRenderer(reason: "commitFailed"),
                       self.externalRenderer.isRunning {
                        await self.reconfigureExternalRendererForCurrentScreens(
                            reason: "stuckRendererRecovery",
                            clearExistingRendererState: false
                        )
                    }
                    return
                }
                await self.rollbackExternalVideoTransaction(
                    requestID: requestID,
                    rollback: rollback,
                    targetScreens: allTargetScreens,
                    preservedVideoScreens: uniqueVideoScreens,
                    reason: "firstFrameOrCommitFailed"
                )
                AppLogger.error(.wallpaper, "外部视频事务失败，已保留旧内容", metadata: [
                    "requestID": requestID,
                    "error": error.localizedDescription,
                    "screens": pendingScreens.map(\.wallpaperScreenIdentifier)
                        .sorted()
                        .joined(separator: ",")
                ])
            }
        }
    }

    private func finishCrossTypeVideoHandoff(
        on screens: [NSScreen], requestToken: WallpaperCrossTypeTransitionCoordinator.RequestToken
    ) async {
        let unique = uniqueScreens(screens)
        guard !unique.isEmpty,
              let subset = WallpaperCrossTypeTransitionCoordinator.shared.subset(requestToken, screens: unique) else { return }
        await WallpaperCrossTypeTransitionCoordinator.shared.commitPreparedContent(
            on: unique,
            requestToken: subset,
            revealPreparedContent: {
                for screen in unique {
                    guard let screenIndex = self.externalScreenIndex(for: screen) else {
                        continue
                    }
                    let response = await self.externalRenderer.sendCommand(
                        .revealPreparedWindow(screen: screenIndex),
                        screen: screenIndex,
                        timeout: 2.0
                    )
                    if response?.hasPrefix("OK") != true {
                        AppLogger.error(.wallpaper, "跨类型视频窗口揭示失败", metadata: [
                            "screenID": screen.wallpaperScreenIdentifier,
                            "response": response ?? "nil"
                        ])
                    }
                }
            }
        ) {
            for screen in unique {
                await WallpaperEngineXBridge.shared
                    .ensureStoppedForNonCLIWallpaperForTransition(for: screen)
                StaticImageWallpaperOverlayManager.shared.clearState(for: screen)
                self.pendingCrossTypeVideoScreenIDs.remove(
                    screen.wallpaperScreenIdentifier
                )
            }
        }
    }

    private func uniqueScreens(_ screens: [NSScreen]) -> [NSScreen] {
        Array(
            Dictionary(
                screens.map { ($0.wallpaperScreenIdentifier, $0) },
                uniquingKeysWith: { first, _ in first }
            ).values
        )
    }

    private func rollbackExternalVideoTransaction(
        requestID: String,
        rollback: ExternalTransitionSourceRollback,
        targetScreens: [NSScreen],
        preservedVideoScreens: [NSScreen],
        reason: String
    ) async {
        let preservedScreenIDs = Set(
            preservedVideoScreens.map(\.wallpaperScreenIdentifier)
        )

        if externalRenderer.isRunning, !preservedScreenIDs.isEmpty {
            externalRenderer.sendCommandFireAndForget(
                .cancelTransition(requestID: requestID)
            )
        }

        if externalRenderer.isRunning {
            for screen in targetScreens
                where !preservedScreenIDs.contains(screen.wallpaperScreenIdentifier) {
                guard let screenIndex = externalScreenIndex(for: screen) else { continue }
                externalRenderer.sendCommandFireAndForget(.stop(screen: screenIndex))
            }
        }

        for screen in targetScreens {
            resetVideoLetterboxState(for: screen.wallpaperScreenIdentifier)
            resetFrameInterpolationState(for: screen.wallpaperScreenIdentifier)
        }
        restoreExternalTransitionSourceState(rollback)

        if externalRenderer.isRunning, rollback.externalRenderingActive {
            externalRenderer.sendCommandFireAndForget(.setMuted(rollback.isMuted))
            for screen in targetScreens {
                let screenID = screen.wallpaperScreenIdentifier
                let hasRestoredVideo =
                    rollback.videoURLByScreen[screenID] != nil
                    || rollback.videoURLByScreenFingerprint[
                        screen.wallpaperScreenFingerprint
                    ] != nil
                guard hasRestoredVideo,
                      let screenIndex = externalScreenIndex(for: screen) else {
                    continue
                }
                externalRenderer.sendCommandFireAndForget(
                    .setVolume(
                        screen: screenIndex,
                        volume: volume(for: screen)
                    )
                )
                if rollback.isPaused
                    || rollback.externalPausedScreenIDs.contains(screenID) {
                    externalRenderer.sendCommandFireAndForget(.pause(screen: screenIndex))
                    showPosterImage(for: screenID)
                } else {
                    externalRenderer.sendCommandFireAndForget(.resume(screen: screenIndex))
                    hidePosterImage(for: screenID)
                }
                applyCropToScreen(screen)
                if let playbackURL = rollback.frameInterpolatedPlaybackURLByScreen[screenID]
                    ?? rollback.videoURLByScreen[screenID]
                    ?? rollback.videoURLByScreenFingerprint[
                        screen.wallpaperScreenFingerprint
                    ] {
                    scheduleVideoLetterboxAnalysis(
                        screenID: screenID,
                        videoURL: playbackURL
                    )
                }
            }
        } else if externalRenderer.isRunning {
            externalRenderer.stopDaemon()
        }

        if !shouldSkipStaticPosterForDynamicLockScreen {
            for screen in targetScreens {
                if let posterURL = rollback.posterURLByScreen[
                    screen.wallpaperScreenIdentifier
                ] ?? rollback.posterURLByScreenFingerprint[
                    screen.wallpaperScreenFingerprint
                ] {
                    applyPosterAsDesktopWallpaperSync(
                        posterURL,
                        targetScreen: screen
                    )
                }
            }
        }

        releaseExternalDisplaySwitchGate(for: targetScreens, reason: reason)
    }

    private func restoreExternalTransitionSourceState(
        _ rollback: ExternalTransitionSourceRollback
    ) {
        currentVideoURL = rollback.currentVideoURL
        currentPosterURL = rollback.currentPosterURL
        isMuted = rollback.isMuted
        isPaused = rollback.isPaused
        usesSharedVideoDecoder = rollback.usesSharedVideoDecoder
        externalRenderingActive = rollback.externalRenderingActive
        videoURLByScreen = rollback.videoURLByScreen
        videoURLByScreenFingerprint = rollback.videoURLByScreenFingerprint
        posterURLByScreen = rollback.posterURLByScreen
        posterURLByScreenFingerprint = rollback.posterURLByScreenFingerprint
        videoTargetScreenIDs = rollback.videoTargetScreenIDs
        videoTargetScreenFingerprints = rollback.videoTargetScreenFingerprints
        externalPausedScreenIDs = rollback.externalPausedScreenIDs
        externalRequestIDByScreenID = rollback.externalRequestIDByScreenID
            externalPresentedScreenIDs = rollback.externalPresentedScreenIDs
            externalOwnedScreenIDs = rollback.externalOwnedScreenIDs
            externalFirstFrameReadyScreenIDs =
                rollback.externalFirstFrameReadyScreenIDs
        externalPendingCommitScreenIDs = rollback.externalPendingCommitScreenIDs
        externalCropRevisionByScreenID = rollback.externalCropRevisionByScreenID
        videoSizes = rollback.videoSizes
        videoLetterboxContentCrops = rollback.videoLetterboxContentCrops
        frameInterpolationDecisionsByScreen =
            rollback.frameInterpolationDecisionsByScreen
        frameInterpolatedPlaybackURLByScreen =
            rollback.frameInterpolatedPlaybackURLByScreen
        persistState()
    }

    private func releaseExternalDisplaySwitchGate(
        for screens: [NSScreen],
        reason: String
    ) {
        let screenIDs = Set(screens.map(\.wallpaperScreenIdentifier))
        guard let activeDisplaySwitchScreenID,
              screenIDs.contains(activeDisplaySwitchScreenID) else {
            return
        }
        releaseDisplaySwitchGate(
            screenID: activeDisplaySwitchScreenID,
            reason: reason
        )
    }

    private func clearExternalDisplaySwitchState(
        for targetScreen: NSScreen?,
        reason: String
    ) {
        if let targetScreen {
            let screenID = targetScreen.wallpaperScreenIdentifier
            pendingDisplaySwitches.removeValue(forKey: screenID)
            if activeDisplaySwitchScreenID == screenID {
                releaseDisplaySwitchGate(
                    screenID: screenID,
                    reason: reason
                )
            }
            return
        }

        displaySwitchReleaseWorkItem?.cancel()
        displaySwitchReleaseWorkItem = nil
        activeDisplaySwitchScreenID = nil
        pendingDisplaySwitches.removeAll()
    }

    private func waitForExternalPresentationReady(
        on screens: [NSScreen],
        generation: UInt64,
        timeout: TimeInterval
    ) async throws {
        let expectedIDs = Set(screens.map(\.wallpaperScreenIdentifier))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            guard externalTransitionGeneration == generation else {
                throw NSError(
                    domain: "VideoWallpaper",
                    code: 2004,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            LocalizationService.shared.t("视频首帧交接已被新的壁纸请求取代")
                    ]
                )
            }
            guard externalRenderingActive, externalRenderer.isRunning else {
                throw NSError(
                    domain: "VideoWallpaper",
                    code: 2005,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            LocalizationService.shared.t("视频渲染子进程在首帧前退出")
                    ]
                )
            }
            if expectedIDs.isSubset(of: externalFirstFrameReadyScreenIDs) {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw NSError(
            domain: "VideoWallpaper",
            code: 2006,
            userInfo: [NSLocalizedDescriptionKey: t("视频渲染子进程首帧等待超时")]
        )
    }

    /// Scene/Web/static requests call this before preparing their replacement.
    /// It prevents an older video-first-frame task from stopping the newer
    /// renderer after a rapid cross-type switch.
    func cancelPendingExternalVideoTransition(reason: String) {
        guard BackgroundRuntimeRole.isHelper else { return }

        guard externalRenderingActive else { return }
        externalTransitionGeneration &+= 1
        let pendingScreens = externalTargetScreens().filter {
            !externalPresentedScreenIDs.contains($0.wallpaperScreenIdentifier)
                || externalPendingCommitScreenIDs.contains($0.wallpaperScreenIdentifier)
        }
        let pendingRequestIDs = Set(
            pendingScreens.compactMap { externalRequestIDByScreenID[$0.wallpaperScreenIdentifier] }
        )
        for requestID in pendingRequestIDs {
            externalRenderer.sendCommandFireAndForget(
                .cancelTransition(requestID: requestID)
            )
        }
        for screen in pendingScreens {
            if let screenIndex = externalScreenIndex(for: screen) {
                externalRenderer.sendCommandFireAndForget(.stop(screen: screenIndex))
            }
            let screenID = screen.wallpaperScreenIdentifier
            externalRequestIDByScreenID.removeValue(forKey: screenID)
            externalFirstFrameReadyScreenIDs.remove(screenID)
            externalPresentedScreenIDs.remove(screenID)
            externalOwnedScreenIDs.remove(screenID)
            externalPausedScreenIDs.remove(screenID)
            externalPendingCommitScreenIDs.remove(screenID)
            videoTargetScreenIDs.remove(screenID)
            videoTargetScreenFingerprints.remove(screen.wallpaperScreenFingerprint)
            videoURLByScreen.removeValue(forKey: screenID)
            videoURLByScreenFingerprint.removeValue(forKey: screen.wallpaperScreenFingerprint)
            posterURLByScreen.removeValue(forKey: screenID)
            posterURLByScreenFingerprint.removeValue(forKey: screen.wallpaperScreenFingerprint)
            resetVideoLetterboxState(for: screenID)
            resetFrameInterpolationState(for: screenID)
        }
        if videoTargetScreenIDs.isEmpty && videoTargetScreenFingerprints.isEmpty {
            cancelExternalRendererRestart()
            externalRenderer.stopDaemon()
            externalRenderingActive = false
            currentVideoURL = nil
            currentPosterURL = nil
        } else if !pendingScreens.isEmpty {
            syncCurrentVideoURL()
            currentPosterURL = posterURLByScreen.values.first
                ?? posterURLByScreenFingerprint.values.first
            persistState()
        }
        releaseExternalDisplaySwitchGate(
            for: pendingScreens,
            reason: "cancelPendingExternalTransition"
        )
        AppLogger.debug(.wallpaper, "取消 external video 跨类型交接", metadata: [
            "reason": reason,
            "generation": externalTransitionGeneration,
            "discardedScreens": pendingScreens
                .map(\.wallpaperScreenIdentifier)
                .sorted()
                .joined(separator: ",")
        ])
    }

    func setMuted(_ muted: Bool) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.muted", ["muted": muted]); return }

        isMuted = muted
        WaifuXPreferences.shared.set(muted, forKey: "wallpaper_is_muted")
        if externalRenderingActive {
            deactivateAudioSession()
            externalRenderer.sendCommandFireAndForget(.setMuted(muted))
            persistState()
            return
        }
        for (screenID, player) in players {
            let screenVolume = volumeByScreen[screenID] ?? volume
            // 工具栏静音需要同时处理播放器音量和已排队 item 的音频轨，避免只静音音量仍唤醒 AirPods。
            applyPlayerAudioPolicy(player, muted: muted, volume: screenVolume)
        }
        updateAudioSession()
        persistState()
    }

    func setVolume(_ newVolume: Double, for targetScreen: NSScreen? = nil) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.volume", ["newVolume": newVolume, "targetScreen": targetScreen]); return }

        let clamped = max(0, min(1, newVolume))
        let sharedPlayerTargets: [NSScreen]
        if usesSharedVideoDecoder, targetScreen != nil {
            sharedPlayerTargets = externalRenderingActive
                ? externalTargetScreens()
                : screensForVideoWallpaperTargets()
        } else {
            sharedPlayerTargets = []
        }

        if externalRenderingActive {
            deactivateAudioSession()
            let commandScreen = sharedPlayerTargets.isEmpty
                ? targetScreen.flatMap(externalScreenIndex(for:))
                : nil
            if targetScreen != nil,
               sharedPlayerTargets.isEmpty,
               commandScreen == nil {
                AppLogger.error(.wallpaper, "外部视频音量目标屏已离线", metadata: [
                    "screenID": targetScreen?.wallpaperScreenIdentifier ?? "nil"
                ])
                return
            }
            if targetScreen == nil || !sharedPlayerTargets.isEmpty {
                volume = clamped
            }
            externalRenderer.sendCommandFireAndForget(
                .setVolume(screen: commandScreen, volume: clamped),
            )
        }
        if !sharedPlayerTargets.isEmpty {
            for screen in sharedPlayerTargets {
                let screenID = screen.wallpaperScreenIdentifier
                volumeByScreen[screenID] = clamped
                volumeByScreenFingerprint[screen.wallpaperScreenFingerprint] = clamped
                players[screenID]?.volume = isMuted ? 0 : Float(clamped)
            }
        } else if let targetScreen = targetScreen {
            let screenID = targetScreen.wallpaperScreenIdentifier
            volumeByScreen[screenID] = clamped
            volumeByScreenFingerprint[targetScreen.wallpaperScreenFingerprint] = clamped
            players[screenID]?.volume = isMuted ? 0 : Float(clamped)
        } else {
            volume = clamped
            volumeByScreen.removeAll()
            volumeByScreenFingerprint.removeAll()
            for player in players.values {
                player.volume = isMuted ? 0 : Float(clamped)
            }
        }
        persistState()
    }

    func refreshGrainOverlay() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.grain", [:]); return }

        let grainEnabled = ArcBackgroundSettings.shared.grainTextureEnabled
        let grainIntensity = ArcBackgroundSettings.shared.grainIntensity

        if externalRenderingActive {
            externalRenderer.sendCommandFireAndForget(
                .setGrainOverlay(
                    screen: nil,
                    intensity: grainEnabled ? grainIntensity : 0
                )
            )
            return
        }

        for window in windows.values {
            guard let containerView = window.contentView as? WallpaperVideoContainerView else { continue }
            if grainEnabled && grainIntensity > 0.01 {
                containerView.showGrainOverlay(intensity: grainIntensity)
            } else {
                containerView.hideGrainOverlay()
            }
        }
    }

    /// 获取指定屏幕的音量（优先使用独立设置，否则回退全局）
    func volume(for screen: NSScreen) -> Double {
        let screenID = screen.wallpaperScreenIdentifier
        return volumeByScreen[screenID] ?? volumeByScreenFingerprint[screen.wallpaperScreenFingerprint] ?? volume
    }

    /// 获取指定视频路径已保存的播放速度；未设置时为 1x。
    func playbackRate(for videoURL: URL) -> Double {
        storedPlaybackRate(for: videoURL)
    }

    /// 获取某块显示器当前视频的播放速度。没有视频时保持 1x。
    func playbackRate(for screen: NSScreen) -> Double {
        guard let videoURL = assignedVideoURL(for: screen) else { return 1.0 }
        return storedPlaybackRate(for: videoURL)
    }

    /// 按视频路径保存并应用播放速度。相同视频在多块屏幕上会一起更新。
    func setPlaybackRate(_ newRate: Double, for screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.screenRate", ["newRate": newRate, "screen": screen]); return }

        guard let videoURL = assignedVideoURL(for: screen) else { return }
        setPlaybackRate(newRate, for: videoURL)
    }

    /// 兼容旧的单屏调用：按当前主视频路径设置播放速度。
    func setPlaybackRate(_ newRate: Double) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.rate", ["newRate": newRate]); return }

        guard let currentVideoURL else { return }
        setPlaybackRate(newRate, for: currentVideoURL)
    }

    private func setPlaybackRate(_ newRate: Double, for videoURL: URL) {
        let rate = Self.clampPlaybackRate(newRate)
        let path = Self.playbackRateStorageKey(for: videoURL)
        playbackRateByPath[path] = rate
        playbackRate = rate
        persistPlaybackRates()

        if externalRenderingActive {
            for screen in externalTargetScreens() where
                assignedVideoURL(for: screen).map(Self.playbackRateStorageKey(for:)) == path {
                guard let screenIndex = externalScreenIndex(for: screen) else { continue }
                externalRenderer.sendCommandFireAndForget(
                    .setRate(screen: screenIndex, rate: rate)
                )
            }
            return
        }

        guard !isPaused else { return }
        var seenPlayers = Set<ObjectIdentifier>()
        for (screenID, player) in players {
            guard playbackRateStorageKey(forScreenID: screenID) == path,
                  player.rate != 0,
                  seenPlayers.insert(ObjectIdentifier(player)).inserted else {
                continue
            }
            playWallpaperPlayer(player, screenID: screenID)
        }
    }

    private static func clampPlaybackRate(_ rate: Double) -> Double {
        min(maxPlaybackRate, max(minPlaybackRate, rate))
    }

    private static func playbackRateStorageKey(for videoURL: URL) -> String {
        videoURL.standardizedFileURL.path
    }

    private func playbackRateStorageKey(forScreenID screenID: String) -> String? {
        if let videoURL = videoURLByScreen[screenID] {
            return Self.playbackRateStorageKey(for: videoURL)
        }
        guard let screen = NSScreen.screens.first(where: {
            $0.wallpaperScreenIdentifier == screenID
        }), let videoURL = videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint] else {
            return nil
        }
        return Self.playbackRateStorageKey(for: videoURL)
    }

    private func storedPlaybackRate(for videoURL: URL) -> Double {
        let path = Self.playbackRateStorageKey(for: videoURL)
        return Self.clampPlaybackRate(playbackRateByPath[path] ?? 1.0)
    }

    private func playbackRate(forScreenID screenID: String) -> Double {
        guard let path = playbackRateStorageKey(forScreenID: screenID) else { return 1.0 }
        return Self.clampPlaybackRate(playbackRateByPath[path] ?? 1.0)
    }

    /// `AVPlayer.play()` always resets the rate to 1x. All resume paths must
    /// route through this helper so a remembered speed survives pause/rebuild.
    private func playWallpaperPlayer(_ player: AVQueuePlayer, screenID: String? = nil) {
        guard !isTerminating, !nativePlaybackInterrupted else { return }
        // 定位中的旧任务若与后续 resume/preroll 重叠，以定位任务收尾为准，
        // 不允许它先按 0 位置起播。
        guard pendingPlaybackResumes[ObjectIdentifier(player)] == nil else { return }
        let resolvedScreenID = screenID
            ?? screenIDsReferencingPlayer(player).sorted().first
        let rate = resolvedScreenID.map(playbackRate(forScreenID:)) ?? 1.0
        player.rate = Float(rate)
    }

    private func loadPlaybackRates() {
        guard let data = defaults.data(forKey: playbackRateByPathKey),
              let decoded = try? JSONDecoder().decode([String: Double].self, from: data) else {
            playbackRateByPath = [:]
            return
        }
        playbackRateByPath = decoded.mapValues(Self.clampPlaybackRate)
    }

    private func persistPlaybackRates() {
        let clamped = playbackRateByPath.mapValues(Self.clampPlaybackRate)
        guard let data = try? JSONEncoder().encode(clamped) else { return }
        defaults.set(data, forKey: playbackRateByPathKey)
    }

    func pauseWallpaper(
        for targetScreen: NSScreen? = nil,
        persistAsUserRequest: Bool = true
    ) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.pause", ["targetScreen": targetScreen, "persistAsUserRequest": persistAsUserRequest]); return }

        if persistAsUserRequest {
            userRequestedPause = true
        }
        capturePlaybackPositions()
        if externalRenderingActive {
            if let targetScreen,
               externalPendingCommitScreenIDs.contains(targetScreen.wallpaperScreenIdentifier) {
                AppLogger.debug(.wallpaper, "外部视频暂停推迟到交接完成", metadata: [
                    "screenID": targetScreen.wallpaperScreenIdentifier
                ])
                return
            }
            if targetScreen == nil, !externalPendingCommitScreenIDs.isEmpty {
                AppLogger.debug(.wallpaper, "外部视频全局暂停推迟到交接完成")
                return
            }
            let screenIdx = targetScreen.flatMap(externalScreenIndex(for:))
            AppLogger.debug(.wallpaper, "外部视频暂停入口", metadata: [
                "target": targetScreen?.localizedName ?? "all",
                "screenIdx": screenIdx.map(String.init) ?? "nil",
                "rendererRunning": String(externalRenderer.isRunning)
            ])
            if let targetScreen, screenIdx == nil {
                AppLogger.error(.wallpaper, "外部视频暂停目标屏已离线", metadata: [
                    "screenID": targetScreen.wallpaperScreenIdentifier
                ])
                return
            }
            if let targetScreen {
                externalPausedScreenIDs.insert(targetScreen.wallpaperScreenIdentifier)
                let activeScreenIDs = Set(externalTargetScreens().map(\.wallpaperScreenIdentifier))
                isPaused = !activeScreenIDs.isEmpty
                    && activeScreenIDs.isSubset(of: externalPausedScreenIDs)
            } else {
                isPaused = true
                externalPausedScreenIDs.formUnion(videoTargetScreenIDs)
            }
            // Put the cover in front before pausing the child. This closes the
            // small handoff window where AVPlayerLayer can clear its drawable
            // before the awaited pause response returns.
            let screensToPause = targetScreen.map { [$0] } ?? externalTargetScreens()
            for screen in screensToPause {
                showPosterImage(for: screen.wallpaperScreenIdentifier)
            }
            queueExternalPauseWithPoster(
                screenIndex: screenIdx,
                targetScreen: targetScreen
            )
            persistState()
            return
        }
        if let targetScreen = targetScreen {
            let screenID = targetScreen.wallpaperScreenIdentifier
            nativePausedScreenIDs.insert(screenID)
            nativePausedScreenFingerprints.insert(targetScreen.wallpaperScreenFingerprint)
            if let player = players[screenID] {
                // 同文件多屏共用一条解码管线时，单屏暂停只能遮住该屏画面，
                // 不能暂停共享 player，否则仍引用它的其它屏也会一起停止。
                let hasPlayingOwner = screenIDsReferencingPlayer(player).contains {
                    !isNativeScreenPaused($0)
                }
                if !hasPlayingOwner {
                    player.pause()
                    player.rate = 0
                } else {
                    showPosterImage(for: screenID)
                }
            } else {
                showPosterImage(for: screenID)
            }
        } else {
            // 暂停所有屏幕的壁纸
            isPaused = true
            nativePausedScreenIDs.formUnion(players.keys)
            for screen in NSScreen.screens where players.keys.contains(screen.wallpaperScreenIdentifier) {
                nativePausedScreenFingerprints.insert(screen.wallpaperScreenFingerprint)
            }
            for player in players.values {
                player.pause()
                // 将 rate 设为 0 确保完全停止渲染
                player.rate = 0
            }
        }
        // 单屏暂停只改 nativePausedScreenIDs（非 @Published），不主动通知的话
        // 观察者（菜单栏弹窗、状态栏）看不到暂停态变化，图标会停在旧样子。
        objectWillChange.send()
        persistState()
    }

    func resumeWallpaper(
        for targetScreen: NSScreen? = nil,
        persistAsUserRequest: Bool = true
    ) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.resume", ["targetScreen": targetScreen, "persistAsUserRequest": persistAsUserRequest]); return }

        guard hasActiveVideoWallpaper else { return }
        if persistAsUserRequest {
            userRequestedPause = false
        } else if userRequestedPause {
            return
        }

        if externalRenderingActive {
            if let targetScreen,
               externalPendingCommitScreenIDs.contains(targetScreen.wallpaperScreenIdentifier) {
                scheduleDeferredResume(
                    for: targetScreen,
                    persistAsUserRequest: persistAsUserRequest
                )
                return
            }
            if targetScreen == nil, !externalPendingCommitScreenIDs.isEmpty {
                scheduleDeferredResume(
                    for: nil,
                    persistAsUserRequest: persistAsUserRequest
                )
                return
            }
            let screenIdx = targetScreen.flatMap(externalScreenIndex(for:))
            if let targetScreen, screenIdx == nil {
                AppLogger.error(.wallpaper, "外部视频恢复目标屏已离线", metadata: [
                    "screenID": targetScreen.wallpaperScreenIdentifier
                ])
                return
            }
            if let targetScreen {
                externalPausedScreenIDs.remove(targetScreen.wallpaperScreenIdentifier)
                let activeScreenIDs = Set(externalTargetScreens().map(\.wallpaperScreenIdentifier))
                isPaused = !activeScreenIDs.isEmpty
                    && activeScreenIDs.isSubset(of: externalPausedScreenIDs)
            } else {
                isPaused = false
                externalPausedScreenIDs.removeAll()
            }
            queueExternalResumeAndHidePoster(
                screenIndex: screenIdx,
                targetScreen: targetScreen
            )
            persistState()
            return
        }

        if let targetScreen = targetScreen {
            // 恢复特定屏幕的壁纸
            let screenID = targetScreen.wallpaperScreenIdentifier
            // 全局暂停后恢复单屏时，剩余屏幕由 nativePausedScreenIDs 继续保持暂停；
            // 清掉全局闸门，否则刚恢复的屏幕仍会被 isPaused(on:) 判成暂停。
            isPaused = false
            nativePausedScreenIDs.remove(screenID)
            nativePausedScreenFingerprints.remove(targetScreen.wallpaperScreenFingerprint)
            if let player = players[screenID] {
                playWallpaperPlayer(player, screenID: screenID)
            }
            hidePosterImage(for: screenID)
        } else {
            // 恢复所有屏幕的壁纸
            isPaused = false
            nativePausedScreenIDs.removeAll()
            nativePausedScreenFingerprints.removeAll()
            for (screenID, player) in players {
                playWallpaperPlayer(player, screenID: screenID)
                hidePosterImage(for: screenID)
            }
        }
        // 同 pauseWallpaper：单屏恢复清 nativePausedScreenIDs 不发通知，这里补上。
        objectWillChange.send()
        persistState()
        if persistAsUserRequest {
            scheduleWakePlaybackWatchdog(reason: "manualResume")
        }
    }

    private func scheduleDeferredResume(
        for targetScreen: NSScreen?,
        persistAsUserRequest: Bool
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            if persistAsUserRequest {
                guard !self.userRequestedPause || self.isPaused else { return }
            } else if self.userRequestedPause {
                return
            }
            self.resumeWallpaper(
                for: targetScreen,
                persistAsUserRequest: persistAsUserRequest
            )
        }
    }

    /// Drop in-flight pause/resume so a stale pause cannot land on the incoming
    /// player after `set`. Generation bump makes the queued task no-op.
    private func invalidateExternalPlaybackControl(reason: String) {
        guard externalPlaybackControlTask != nil else { return }
        externalPlaybackControlGeneration &+= 1
        externalPlaybackControlTask?.cancel()
        externalPlaybackControlTask = nil
        AppLogger.debug(.wallpaper, "作废排队中的外部播放控制", metadata: [
            "reason": reason
        ])
    }

    /// 等待排队的暂停/恢复任务完成；异常卡死时最多等 15s，避免拖住事务门
    /// （卡死的任务链会随 renderer 重启自然失效）。
    private func waitForExternalPlaybackControl() async {
        let waitStart = Date()
        while let task = externalPlaybackControlTask {
            let remaining = 15.0 - Date().timeIntervalSince(waitStart)
            guard remaining > 0 else {
                AppLogger.error(.wallpaper, "外部播放控制任务超时，跳过等待")
                return
            }
            let lock = NSLock()
            var didResume = false
            let finished = await withCheckedContinuation { continuation in
                let resumeOnce: (Bool) -> Void = { value in
                    lock.lock()
                    guard !didResume else {
                        lock.unlock()
                        return
                    }
                    didResume = true
                    lock.unlock()
                    continuation.resume(returning: value)
                }
                Task { @MainActor in
                    await task.value
                    resumeOnce(true)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining) {
                    resumeOnce(false)
                }
            }
            guard finished else {
                AppLogger.error(.wallpaper, "外部播放控制任务超时，跳过等待")
                return
            }
        }
    }

    private func enqueueExternalPlaybackControl(
        _ operation: @escaping @MainActor (VideoWallpaperManager) async -> Void
    ) {
        externalPlaybackControlGeneration &+= 1
        let generation = externalPlaybackControlGeneration
        let previousTask = externalPlaybackControlTask
        let task = Task { @MainActor [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self,
                  self.externalPlaybackControlGeneration == generation else {
                return
            }
            await operation(self)
            if self.externalPlaybackControlGeneration == generation {
                self.externalPlaybackControlTask = nil
            }
        }
        externalPlaybackControlTask = task
    }

    private func queueExternalPauseWithPoster(
        screenIndex: Int?,
        targetScreen: NSScreen?
    ) {
        enqueueExternalPlaybackControl { manager in
            if let targetScreen,
               manager.externalPendingCommitScreenIDs.contains(
                   targetScreen.wallpaperScreenIdentifier
               ) {
                AppLogger.debug(.wallpaper, "外部视频暂停已过期：交接进行中", metadata: [
                    "screenID": targetScreen.wallpaperScreenIdentifier
                ])
                return
            }
            guard manager.externalRenderingActive,
                  manager.externalRenderer.isRunning else {
                AppLogger.error(.wallpaper, "外部视频暂停被丢弃：renderer 未运行", metadata: [
                    "extActive": String(manager.externalRenderingActiveForDiagnostics),
                    "screen": screenIndex.map(String.init) ?? "all"
                ])
                return
            }

            let response = await manager.sendExternalPlaybackControl(
                .pause(screen: screenIndex),
                screen: screenIndex
            )
            guard response?.hasPrefix("OK") == true else {
                AppLogger.error(.wallpaper, "外部视频暂停命令失败", metadata: [
                    "screen": screenIndex.map(String.init) ?? "all",
                    "response": response ?? "nil"
                ])
                return
            }
            AppLogger.debug(.wallpaper, "外部视频暂停命令成功 ✓", metadata: [
                "screen": screenIndex.map(String.init) ?? "all",
                "response": response ?? ""
            ])

            let screens = targetScreen.map { [$0] } ?? manager.externalTargetScreens()
            for screen in screens {
                await manager.showExternalPosterAwaitingCommand(for: screen)
            }
        }
    }

    private func queueExternalResumeAndHidePoster(
        screenIndex: Int?,
        targetScreen: NSScreen?
    ) {
        enqueueExternalPlaybackControl { manager in
            if let targetScreen,
               manager.externalPendingCommitScreenIDs.contains(
                   targetScreen.wallpaperScreenIdentifier
               ) {
                return
            }
            guard manager.externalRenderingActive,
                  manager.externalRenderer.isRunning else {
                AppLogger.error(.wallpaper, "外部视频恢复被丢弃：renderer 未运行", metadata: [
                    "extActive": String(manager.externalRenderingActiveForDiagnostics),
                    "screen": screenIndex.map(String.init) ?? "all"
                ])
                return
            }

            let response = await manager.sendExternalPlaybackControl(
                .resume(screen: screenIndex),
                screen: screenIndex
            )
            guard response?.hasPrefix("OK") == true else {
                AppLogger.error(.wallpaper, "外部视频恢复命令失败", metadata: [
                    "screen": screenIndex.map(String.init) ?? "all",
                    "response": response ?? "nil"
                ])
                if let targetScreen {
                    let screenID = targetScreen.wallpaperScreenIdentifier
                    manager.externalPausedScreenIDs.insert(screenID)
                    let activeScreenIDs = Set(
                        manager.externalTargetScreens().map(\.wallpaperScreenIdentifier)
                    )
                    manager.isPaused = !activeScreenIDs.isEmpty
                        && activeScreenIDs.isSubset(
                            of: manager.externalPausedScreenIDs
                        )
                } else {
                    manager.isPaused = true
                    manager.externalPausedScreenIDs.formUnion(
                        manager.videoTargetScreenIDs
                    )
                }
                return
            }

            let screens = targetScreen.map { [$0] } ?? manager.externalTargetScreens()
            for screen in screens {
                await manager.hideExternalPosterAwaitingCommand(for: screen)
            }
        }
    }

    /// Playback control can time out while a previous renderer command is
    /// still unwinding on the child main actor. Retry once behind that command
    /// so the host state does not diverge from the actual player state.
    private func sendExternalPlaybackControl(
        _ command: VideoRendererProcessController.Command,
        screen: Int?
    ) async -> String? {
        var response = await externalRenderer.sendCommand(
            command,
            screen: screen,
            timeout: Self.externalRendererPlaybackControlTimeout
        )
        guard response?.hasPrefix("OK") != true else {
            return response
        }
        try? await Task.sleep(for: .milliseconds(150))
        response = await externalRenderer.sendCommand(
            command,
            screen: screen,
            timeout: Self.externalRendererPlaybackControlTimeout
        )
        return response
    }

    private func showExternalPosterAwaitingCommand(for screen: NSScreen) async {
        let screenID = screen.wallpaperScreenIdentifier
        guard externalRenderingActive,
              let currentScreen = NSScreen.screens.first(where: {
                  $0.wallpaperScreenIdentifier == screenID
              }),
              let requestedPosterURL = posterURL(for: currentScreen) else {
            return
        }

        let localURL: URL?
        if requestedPosterURL.isFileURL,
           FileManager.default.fileExists(atPath: requestedPosterURL.path) {
            localURL = requestedPosterURL
        } else {
            localURL = await materializeExternalPoster(
                requestedPosterURL,
                screenID: screenID
            )
        }
        guard let localURL,
              externalRenderingActive,
              posterURL(for: currentScreen)?.standardizedFileURL
                  == requestedPosterURL.standardizedFileURL,
              let currentIndex = externalScreenIndex(for: currentScreen) else {
            return
        }

        let response = await externalRenderer.sendCommand(
            .showPoster(screen: currentIndex, path: localURL.path),
            screen: currentIndex,
            timeout: Self.externalRendererPlaybackControlTimeout
        )
        guard response?.hasPrefix("OK") == true else {
            AppLogger.error(.wallpaper, "外部视频 poster 显示命令失败", metadata: [
                "screen": currentIndex,
                "response": response ?? "nil"
            ])
            return
        }
    }

    private func hideExternalPosterAwaitingCommand(for screen: NSScreen) async {
        let screenID = screen.wallpaperScreenIdentifier
        guard externalRenderingActive,
              !externalPendingCommitScreenIDs.contains(screenID),
              !externalIsPaused(screenID: screenID),
              let currentScreen = NSScreen.screens.first(where: {
                  $0.wallpaperScreenIdentifier == screenID
              }),
              let screenIndex = externalScreenIndex(for: currentScreen) else {
            return
        }

        let response = await externalRenderer.sendCommand(
            .hidePoster(screen: screenIndex),
            screen: screenIndex,
            timeout: Self.externalRendererPlaybackControlTimeout
        )
        guard response?.hasPrefix("OK") == true else {
            AppLogger.error(.wallpaper, "外部视频 poster 隐藏命令失败", metadata: [
                "screen": screenIndex,
                "response": response ?? "nil"
            ])
            return
        }
    }

    /// Restores the just-finished video when the scheduler cannot apply any valid
    /// successor in "Play to End" mode. The poster stays visible until the first frame
    /// is ready, so a failed rotation cannot leave the desktop black.
    func resumeOnEndVideoAfterFailedSwitch(for targetScreen: NSScreen) {
        guard BackgroundRuntimeRole.isHelper else { return }

        if externalRenderingActive {
            guard let screenIndex = externalScreenIndex(for: targetScreen) else { return }
            showPosterImage(for: targetScreen.wallpaperScreenIdentifier)
            externalRenderer.sendCommandFireAndForget(
                .seek(screen: screenIndex, time: 0)
            )
            guard !isPaused else { return }
            externalRenderer.sendCommandFireAndForget(.resume(screen: screenIndex))
            externalPausedScreenIDs.remove(targetScreen.wallpaperScreenIdentifier)
            hidePosterImage(for: targetScreen.wallpaperScreenIdentifier)
            return
        }
        let screenID = targetScreen.wallpaperScreenIdentifier
        guard let player = players[screenID] else { return }

        showPosterImage(for: screenID)
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
            guard let player else { return }
            DispatchQueue.main.async {
                guard let self, self.players[screenID] === player else { return }
                guard self.shouldPlayNativeVideo(for: screenID) else { return }

                self.playWallpaperPlayer(player, screenID: screenID)
                self.hidePosterImage(for: screenID)
            }
        }
    }

    /// Global sync can attach one player to several display windows. When a
    /// rotation fails, restore every poster layer that observed that player.
    func resumeOnEndVideosAfterFailedGlobalSwitch(for targetScreens: [NSScreen]) {
        guard BackgroundRuntimeRole.isHelper else { return }

        if externalRenderingActive {
            for screen in targetScreens {
                resumeOnEndVideoAfterFailedSwitch(for: screen)
            }
            return
        }
        var playerGroups: [(player: AVQueuePlayer, screenIDs: [String])] = []

        for screen in targetScreens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let player = players[screenID] else { continue }

            if let index = playerGroups.firstIndex(where: { $0.player === player }) {
                playerGroups[index].screenIDs.append(screenID)
            } else {
                playerGroups.append((player: player, screenIDs: [screenID]))
            }
            showPosterImage(for: screenID)
        }

        for group in playerGroups {
            group.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player = group.player] _ in
                guard let player else { return }
                DispatchQueue.main.async {
                    guard let self, self.shouldPlayNativePlayer(player) else { return }
                    self.playWallpaperPlayer(
                        player,
                        screenID: group.screenIDs.sorted().first
                    )
                    for screenID in group.screenIDs where self.players[screenID] === player {
                        self.hidePosterImage(for: screenID)
                    }
                }
            }
        }
    }

    /// 获取当前正在播放动态壁纸的显示器
    var activeScreens: [NSScreen] {
        if BackgroundRuntimeRole.isRemoteUI { return NSScreen.screens.filter { remoteActiveScreenIDs.contains($0.wallpaperScreenIdentifier) } }
        if externalRenderingActive {
            return externalTargetScreens()
        }
        let activeScreenIDs = Set(players.keys)
        return NSScreen.screens.filter { screen in
            activeScreenIDs.contains(screen.wallpaperScreenIdentifier)
        }
    }

    /// 当前仍在输出帧的屏幕集合；已被暂停（rate == 0）的屏幕不包含在内。
    var playingScreenIDs: Set<String> {
        if BackgroundRuntimeRole.isRemoteUI { return remotePlayingScreenIDs }
        if externalRenderingActive {
            return Set(externalTargetScreens().compactMap { screen in
                let screenID = screen.wallpaperScreenIdentifier
                return externalIsPaused(screenID: screenID) ? nil : screenID
            })
        }
        return Set(players.compactMap { screenID, player in
            player.rate != 0 ? screenID : nil
        })
    }

    /// 检测指定屏幕是否有正在播放的动态壁纸
    func hasActiveWallpaper(on screen: NSScreen) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteActiveScreenIDs.contains(screen.wallpaperScreenIdentifier) }
        let screenID = screen.wallpaperScreenIdentifier
        if externalRenderingActive {
            return videoTargetScreenIDs.contains(screenID)
                || videoTargetScreenFingerprints.contains(screen.wallpaperScreenFingerprint)
        }
        return players[screenID] != nil
    }

    /// 跨类型切换在新内容准备期间需要保留旧视频窗口。调用方用这个快照决定
    /// 是立即 teardown，还是等新内容首帧就绪后再提交。
    func hasNativeVideoWallpaper(on screens: [NSScreen]) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return screens.contains { remoteActiveScreenIDs.contains($0.wallpaperScreenIdentifier) } }
        // 子进程渲染路径：检查是否有目标屏正在通过子进程渲染
        if externalRenderingActive {
            return screens.contains {
                externalLiveVideoScreenIDs.contains($0.wallpaperScreenIdentifier)
            }
        }
        return screens.contains { screen in
            let screenID = screen.wallpaperScreenIdentifier
            return presentedVideoScreenIDs.contains(screenID) && windows[screenID] != nil
        }
    }

    /// Scene/Web 会在旧视频仍播放时创建同级 desktop window。加载窗口默认会被
    /// WindowServer 放到同层最前，造成“新第一帧提前闪一下”。准备阶段周期性
    /// 把旧视频窗提回最前即可让新内容在后方持续播放、完全不可见地预热。
    func keepNativeVideoPresentationFront(on screens: [NSScreen]) {
        guard BackgroundRuntimeRole.isHelper else { return }

        // 子进程窗口不属于主进程的 NSWindow 集合。它在设置新 Scene/Web
        // 期间保持自己的桌面层；真正的交接由 ready/timeout 状态机在提交点
        // 调用 stopNativeVideoWallpaperOnly 完成。
        if externalRenderingActive {
            for screen in screens {
                guard externalPresentedScreenIDs.contains(
                    screen.wallpaperScreenIdentifier
                ) else {
                    continue
                }
                guard let screenIndex = externalScreenIndex(for: screen) else { continue }
                externalRenderer.sendCommandFireAndForget(.bringToFront(screen: screenIndex))
            }
            return
        }
        for screen in screens {
            guard presentedVideoScreenIDs.contains(screen.wallpaperScreenIdentifier) else { continue }
            guard let entry = existingVideoWindowEntry(for: screen) else { continue }
            entry.window.orderFrontRegardless()
            entry.window.displayIfNeeded()
        }
        CATransaction.flush()
    }

    /// 对指定屏应用当前可视区域 crop 配置；源尺寸和屏幕尺寸均使用物理像素。
    /// 视频尺寸异步就绪前使用屏幕像素尺寸，元数据加载后再重算。
    func applyCropToScreen(_ screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.crop", ["screen": screen]); return }

        let screenID = screen.wallpaperScreenIdentifier
        let settings = DisplayCropSettingsStore.shared.settings(for: screen)
        let screenPixelSize = CGSize(
            width: screen.frame.width * screen.backingScaleFactor,
            height: screen.frame.height * screen.backingScaleFactor
        )
        let wallpaperSize = videoSizes[screenID] ?? screenPixelSize
        // Non-fill modes use the original image, including any encoded borders.
        let contentCrop = autoRemoveVideoLetterboxEnabled
            && (!settings.shouldApplyCrop || settings.displayMode == .fill)
            ? videoLetterboxContentCrops[screenID]?.cropRect : nil
        let contentSize = contentCrop.map {
            CGSize(width: max(1, wallpaperSize.width * $0.w),
                   height: max(1, wallpaperSize.height * $0.h))
        } ?? wallpaperSize
        var layout = CropLayoutEngine.compute(
            wallpaperSize: contentSize,
            screenSize: screenPixelSize,
            settings: settings
        )
        if let contentCrop {
            let crop = layout.wallpaperCropRect
            layout.wallpaperCropRect = UnitRect(
                x: contentCrop.x + crop.x * contentCrop.w,
                y: contentCrop.y + crop.y * contentCrop.h,
                w: crop.w * contentCrop.w,
                h: crop.h * contentCrop.h
            )
        }
        if externalRenderingActive {
            guard WallpaperPresentationLayerTree.geometry(for: layout, in: CGRect(origin: .zero, size: screenPixelSize)) != nil else {
                AppLogger.warn(.wallpaper, "External video layout rejected: tile copy budget exceeded")
                return
            }
            guard let screenIndex = externalScreenIndex(for: screen) else { return }
            let crop = CGRect(x: layout.wallpaperCropRect.x, y: layout.wallpaperCropRect.y,
                              width: layout.wallpaperCropRect.w, height: layout.wallpaperCropRect.h)
            let viewport = CGRect(x: layout.viewportRect.x, y: layout.viewportRect.y,
                                  width: layout.viewportRect.w, height: layout.viewportRect.h)
            let revision = (externalCropRevisionByScreenID[screenID] ?? 0) &+ 1
            externalCropRevisionByScreenID[screenID] = revision
            externalRenderer.sendCommandFireAndForget(
                .setCrop(
                    screen: screenIndex,
                    crop: crop,
                    viewport: viewport,
                    letterboxColor: settings.shouldApplyCrop ? settings.letterboxColorHex : "000000",
                    revision: revision,
                    tiled: layout.isTiled
                )
            )
            return
        }

        guard let window = windows[screenID],
              let containerView = window.contentView as? WallpaperVideoContainerView,
              players[screenID] != nil else { return }
        if containerView.applyCropLayout(layout) {
            window.backgroundColor = NSColor(cgColor: layout.letterboxColor) ?? .black
        }
    }

    func refreshAutoRemoveVideoLetterbox() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.letterbox", [:]); return }

        guard autoRemoveVideoLetterboxEnabled else {
            for task in videoLetterboxAnalysisTasks.values { task.cancel() }
            videoLetterboxAnalysisTasks.removeAll()
            videoLetterboxContentCrops.removeAll()
            for screen in activeScreens {
                applyCropToScreen(screen)
            }
            return
        }

        for screen in activeScreens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let videoURL = videoURLByScreen[screenID]
                ?? videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint] else {
                continue
            }
            scheduleVideoLetterboxAnalysis(screenID: screenID, videoURL: videoURL)
        }
    }

    func refreshFrameInterpolationSettings() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.interpolation", [:]); return }

        for task in frameInterpolationAnalysisTasks.values { task.cancel() }
        frameInterpolationAnalysisTasks.removeAll()
        frameInterpolationDecisionsByScreen.removeAll()

        if externalRenderingActive {
            refreshExternalFrameInterpolationPlayback()
            for screen in activeScreens {
                guard let videoURL = assignedVideoURL(for: screen)
                    ?? currentVideoURL else {
                    continue
                }
                prepareExternalFrameInterpolation(
                    screenID: screen.wallpaperScreenIdentifier,
                    screen: screen,
                    videoURL: videoURL
                )
            }
            return
        }

        for screen in activeScreens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let window = windows[screenID],
                  let containerView = window.contentView as? WallpaperVideoContainerView,
                  let player = players[screenID],
                  let item = player.currentItem,
                  let videoURL = videoURLByScreen[screenID]
                    ?? videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint]
                    ?? currentVideoURL else {
                continue
            }
            prepareFrameInterpolation(
                screenID: screenID,
                screen: screen,
                videoURL: videoURL,
                player: player,
                item: item,
                containerView: containerView
            )
        }
    }

    @objc private func handleCropDidChange(_ note: Notification) {
        guard let requested = note.userInfo?["screenID"] as? String else { return }
        for screen in NSScreen.screens where requested == "*" || screen.wallpaperScreenIdentifier == requested {
            applyCropToScreen(screen)
        }
    }

    /// AVFoundation naturalSize does not include the portrait/rotation transform.
    private static func orientedPixelSize(of track: AVAssetTrack) async -> CGSize? {
        guard let naturalSize = try? await track.load(.naturalSize),
              let preferredTransform = try? await track.load(.preferredTransform) else { return nil }
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let size = CGSize(width: abs(transformed.width), height: abs(transformed.height))
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// 供 overlay 预览取视频经过 preferredTransform 后的真实像素尺寸。
    func videoSize(for screen: NSScreen) -> CGSize? {
        videoSizes[screen.wallpaperScreenIdentifier]
    }

    /// 换片复用窗口时异步加载新视频的真实像素尺寸并重算 crop。
    /// 复用窗不经过 createWindow 的尺寸加载；缺了这一步会沿用上一个视频的尺寸
    /// 计算 fill/fit crop，而 playerLayer 是 .resize 拉伸——两视频比例不同时
    /// （如 16:9 → 2.36:1 超宽）画面会被明显挤压且不会自愈。
    /// isCurrent 由调用方提供换片请求的身份守卫（player/window 或 readinessToken），
    /// 请求被顶替后不得再提交布局。尺寸通常在隐藏层预热期就绪；万一晚于揭开，
    /// 这里补一次 applyCropToScreen 兜底，把可见的错误几何窗口压到最短。
    private func refreshVideoSizeForReplacement(
        screenID: String,
        videoURL: URL,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        Task { [weak self, videoURL] in
            let asset = AVURLAsset(url: videoURL)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let size = await Self.orientedPixelSize(of: track) else { return }
            await MainActor.run {
                guard let self, isCurrent(),
                      let screen = NSScreen.screens.first(where: {
                          $0.wallpaperScreenIdentifier == screenID
                      }),
                      self.videoURL(for: screen)?.standardizedFileURL == videoURL.standardizedFileURL else {
                    return
                }
                self.videoSizes[screenID] = size
                self.applyCropToScreen(screen)
            }
        }
    }

    private func scheduleVideoLetterboxAnalysis(screenID: String, videoURL: URL) {
        guard autoRemoveVideoLetterboxEnabled else { return }
        guard videoLetterboxAnalysisTasks[screenID] == nil else { return }

        let cacheKey = videoLetterboxCacheKey(for: videoURL)
        if let cached = videoLetterboxCropCache[cacheKey] {
            videoLetterboxContentCrops[screenID] = cached
            if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                applyCropToScreen(screen)
            }
            return
        }
        if videoLetterboxNoCropCache.contains(cacheKey) {
            videoLetterboxContentCrops.removeValue(forKey: screenID)
            if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                applyCropToScreen(screen)
            }
            return
        }

        let task = Task.detached(priority: .utility) {
            await VideoLetterboxAnalyzer.analyze(url: videoURL)
        }
        let analysisRevision = "\(cacheKey)|\(UUID().uuidString)"
        videoLetterboxAnalysisRevisionByScreen[screenID] = analysisRevision
        videoLetterboxAnalysisTasks[screenID] = task

        Task { @MainActor [weak self] in
            let crop = await task.value
            guard let self else { return }
            guard self.videoLetterboxAnalysisRevisionByScreen[screenID] == analysisRevision else {
                return
            }
            self.videoLetterboxAnalysisTasks.removeValue(forKey: screenID)
            self.videoLetterboxAnalysisRevisionByScreen.removeValue(forKey: screenID)
            guard self.autoRemoveVideoLetterboxEnabled else { return }
            let currentScreen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID })
            let currentVideoURL = self.frameInterpolatedPlaybackURLByScreen[screenID]
                ?? self.videoURLByScreen[screenID]
                ?? currentScreen.flatMap { self.videoURLByScreenFingerprint[$0.wallpaperScreenFingerprint] }
            guard let currentVideoURL,
                  currentVideoURL.standardizedFileURL == videoURL.standardizedFileURL,
                  self.videoLetterboxCacheKey(for: currentVideoURL) == cacheKey else {
                return
            }

            if let crop {
                self.videoLetterboxCropCache[cacheKey] = crop
                self.videoLetterboxContentCrops[screenID] = crop
            } else {
                self.videoLetterboxNoCropCache.insert(cacheKey)
                self.videoLetterboxContentCrops.removeValue(forKey: screenID)
            }

            if let screen = currentScreen {
                self.applyCropToScreen(screen)
            }
        }
    }

    private func videoLetterboxCacheKey(for url: URL) -> String {
        guard url.isFileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return url.standardizedFileURL.path
        }
        let size = attrs[.size] as? UInt64 ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(url.standardizedFileURL.path)|\(inode)|\(size)|\(modified)"
    }

    private func prepareFrameInterpolation(
        screenID: String,
        screen: NSScreen,
        videoURL: URL,
        player: AVQueuePlayer,
        item: AVPlayerItem,
        containerView: WallpaperVideoContainerView
    ) {
        let targetFPS = frameInterpolationTargetFPS(for: screen)
        // 手动补帧始终可用；设壁纸路径只做 FPS 探测与记录修复，不会自动入队。
        guard targetFPS > 0 else {
            resetFrameInterpolation(for: screenID, player: player, item: item)
            frameInterpolationDebugPrint("目标 FPS 无效：跳过补帧。目标 FPS：\(targetFPS)，视频：\(videoURL.path)")
            return
        }

        if let record = VideoOptimizationQueueService.shared.completedRecord(videoURL: videoURL, satisfying: targetFPS) {
            resetFrameInterpolation(for: screenID, player: player, item: item)
            frameInterpolationDebugPrint("已有补帧完成记录覆盖当前目标 FPS：记录 FPS=\(record.targetFPS)，目标 FPS=\(targetFPS)，跳过补帧。视频：\(videoURL.path)")
            return
        }

        if let activeTargetFPS = VideoOptimizationQueueService.shared.activeInterpolationTargetFPS(videoURL: videoURL),
           activeTargetFPS >= targetFPS {
            frameInterpolationDebugPrint("已有补帧任务覆盖当前目标 FPS：任务 FPS=\(activeTargetFPS)，目标 FPS=\(targetFPS)，跳过重复分析。视频：\(videoURL.path)")
            return
        }

        let targetMode = "固定档位"
        frameInterpolationDebugPrint("开始准备补帧：目标 FPS=\(targetFPS)，模式=\(targetMode)，屏幕=\(screen.localizedName)，视频：\(videoURL.path)")

        guard frameInterpolationAnalysisTasks[screenID] == nil else {
            frameInterpolationDebugPrint("FPS 分析已在进行中：本次不重复启动。")
            return
        }

        frameInterpolationDebugPrint("后台读取视频原始 FPS...")
        let task = Task.detached(priority: .utility) {
            await VideoFrameInterpolationAnalyzer.decision(for: videoURL, targetFPS: targetFPS)
        }
        frameInterpolationAnalysisTasks[screenID] = task

        Task { @MainActor [weak self, weak player, weak item, weak containerView] in
            let decision = await task.value
            guard let self else { return }
            self.frameInterpolationAnalysisTasks.removeValue(forKey: screenID)

            let currentScreen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID })
            let currentVideoURL = self.videoURLByScreen[screenID]
                ?? currentScreen.flatMap { self.videoURLByScreenFingerprint[$0.wallpaperScreenFingerprint] }
                ?? self.currentVideoURL
            guard currentVideoURL?.standardizedFileURL == videoURL.standardizedFileURL,
                  let player,
                  let item,
                  let containerView else {
                return
            }
            self.applyFrameInterpolationDecision(
                decision,
                screenID: screenID,
                videoURL: videoURL,
                player: player,
                item: item,
                containerView: containerView
            )
        }
    }

    private func prepareExternalFrameInterpolation(
        screenID: String,
        screen: NSScreen,
        videoURL: URL
    ) {
        let targetFPS = frameInterpolationTargetFPS(for: screen)
        guard targetFPS > 0 else {
            frameInterpolationDecisionsByScreen.removeValue(forKey: screenID)
            return
        }

        if VideoOptimizationQueueService.shared.completedRecord(
            videoURL: videoURL,
            satisfying: targetFPS
        ) != nil {
            frameInterpolationDecisionsByScreen.removeValue(forKey: screenID)
            return
        }

        if let activeTargetFPS =
            VideoOptimizationQueueService.shared.activeInterpolationTargetFPS(
                videoURL: videoURL
            ),
           activeTargetFPS >= targetFPS {
            return
        }
        guard frameInterpolationAnalysisTasks[screenID] == nil else { return }

        let task = Task.detached(priority: .utility) {
            await VideoFrameInterpolationAnalyzer.decision(
                for: videoURL,
                targetFPS: targetFPS
            )
        }
        frameInterpolationAnalysisTasks[screenID] = task

        Task { @MainActor [weak self] in
            let decision = await task.value
            guard let self else { return }
            self.frameInterpolationAnalysisTasks.removeValue(forKey: screenID)
            guard let currentScreen = NSScreen.screens.first(where: {
                $0.wallpaperScreenIdentifier == screenID
            }),
            self.assignedVideoURL(for: currentScreen)?.standardizedFileURL
                == videoURL.standardizedFileURL else {
                return
            }
            self.frameInterpolationDecisionsByScreen[screenID] = decision
            let sourceFPS = decision.sourceFPS.map {
                String(format: "%.2f", $0)
            } ?? "未知"
            frameInterpolationDebugPrint(
                "External FPS 分析完成：原始 FPS=\(sourceFPS)，目标 FPS=\(decision.targetFPS)，是否需要补帧=\(decision.shouldInterpolate ? "是" : "否")，原因：\(decision.reason)"
            )
        }
    }

    private func applyFrameInterpolationDecision(
        _ decision: VideoFrameInterpolationDecision,
        screenID: String,
        videoURL: URL,
        player: AVQueuePlayer,
        item: AVPlayerItem,
        containerView: WallpaperVideoContainerView
    ) {
        frameInterpolationDecisionsByScreen[screenID] = decision
        let sourceFPS = decision.sourceFPS.map { String(format: "%.2f", $0) } ?? "未知"
        frameInterpolationDebugPrint("FPS 分析完成：原始 FPS=\(sourceFPS)，目标 FPS=\(decision.targetFPS)，是否需要补帧=\(decision.shouldInterpolate ? "是" : "否")，原因：\(decision.reason)")

        guard decision.shouldInterpolate else {
            if decision.reason.contains("已达到或高于目标 FPS"),
               VideoOptimizationQueueService.shared.completedRecord(videoURL: videoURL) != nil {
                VideoOptimizationQueueService.shared.markCompleted(
                    videoURL: videoURL,
                    title: videoURL.deletingPathExtension().lastPathComponent,
                    targetFPS: decision.targetFPS
                )
                frameInterpolationDebugPrint("当前文件已满足目标 FPS：已修复补帧完成记录。目标 FPS=\(decision.targetFPS)，视频：\(videoURL.path)")
            }
            resetFrameInterpolation(for: screenID, player: player, item: item)
            return
        }

        // 禁止任何自动补帧：调度/设壁纸只读现成资源。
        // 补帧只能由用户在队列里手动添加；完成后由队列原地替换源文件，
        // 若当前仍在播该路径，再统一走 reloadPlaybackAfterInPlaceInterpolation。
        frameInterpolationDebugPrint("视频需要补帧：已禁用自动入队，继续播放原资源。视频=\(videoURL.lastPathComponent)")
        resetFrameInterpolation(for: screenID, player: player, item: item)
    }

    private func replacePlayerWithInterpolatedVideoIfNeeded(
        screenID: String,
        sourceURL: URL,
        outputURL: URL,
        forceReload: Bool = false,
        markAsInterpolated: Bool = true
    ) {
        // 原地补帧完成后的播放切换不再依赖已废弃的「启用视频补帧」总开关。
        guard let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
              windows[screenID] != nil,
              let window = windows[screenID],
              let containerView = window.contentView as? WallpaperVideoContainerView else {
            return
        }

        // Keep the same source resolution as reloadPlaybackAfterInPlaceReplacement:
        // after sleep/reconnect a screen may only be keyed by fingerprint.
        let activeSourceURL = videoURLByScreen[screenID]
            ?? videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint]
            ?? currentVideoURL
        guard activeSourceURL?.standardizedFileURL == sourceURL.standardizedFileURL else {
            return
        }
        guard forceReload
            || frameInterpolatedPlaybackURLByScreen[screenID]?.standardizedFileURL
                != outputURL.standardizedFileURL else {
            return
        }

        let oldPlayer = players[screenID]
        let oldLooper = loopers[screenID]
        let schedulerConfig = WallpaperSchedulerService.shared.config.resolvedDisplayConfig(for: screenID)
        let isOnEndMode = schedulerConfig.isEnabled && schedulerConfig.isOnEndMode
        print("[VideoWallpaperManager] Screen \(screenID): schedulerConfig.isEnabled=\(schedulerConfig.isEnabled), schedulerConfig.isOnEndMode=\(schedulerConfig.isOnEndMode), computed isOnEndMode=\(isOnEndMode), will set enableLooping=\(!isOnEndMode)")
        // Drop this screen's map entry first so resolve can reuse another screen's player,
        // but not this screen's about-to-be-replaced instance.
        players.removeValue(forKey: screenID)
        if oldLooper != nil {
            loopers.removeValue(forKey: screenID)
        }
        let components = resolvePlayerComponents(
            for: screen,
            videoURL: outputURL,
            muted: isMuted,
            enableLooping: !isOnEndMode
        )
        assignPlayerComponents(components, to: screenID)

        // Re-anchor both maps so later hot reloads do not depend on fingerprint alone.
        videoURLByScreen[screenID] = sourceURL
        videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = sourceURL
        if markAsInterpolated {
            frameInterpolatedPlaybackURLByScreen[screenID] = outputURL
        } else {
            frameInterpolatedPlaybackURLByScreen.removeValue(forKey: screenID)
        }
        containerView.playerLayer.videoGravity = .resize
        containerView.attachPlayer(components.player)
        applyCropToScreen(screen)
        applyPlayerAudioPolicy(components.player, muted: isMuted, volume: volumeByScreen[screenID] ?? volume)
        if shouldPlayNativeVideo(for: screenID) {
            playWallpaperPlayer(components.player, screenID: screenID)
        }

        if isOnEndMode {
            onEndModeScreens.insert(screenID)
            setupPlaybackEndObserver(for: screenID, player: components.player, item: components.item)
        }

        if let oldPlayer, oldPlayer !== components.player {
            releasePlayerIfUnreferenced(oldPlayer, looper: oldLooper)
            rehomePlaybackEndObserverIfNeeded(for: oldPlayer, preferredScreenID: nil)
        }
        frameInterpolationDebugPrint("播放器已刷新：优化源视频=\(sourceURL.lastPathComponent)，播放文件=\(outputURL.lastPathComponent)")
    }

    /// Rebinds the external renderer to an already completed interpolation
    /// artifact. The optimization queue replaces files in place, so the
    /// artifact is commonly the same URL; sending `set` is still required to
    /// make the child process rebuild its AVPlayer item.
    private func refreshExternalFrameInterpolationPlayback() {
        guard externalRenderingActive, externalRenderer.isRunning else { return }
        let requestID = UUID().uuidString

        for screen in externalTargetScreens() {
            let screenID = screen.wallpaperScreenIdentifier
            guard let sourceURL = videoURLByScreen[screenID]
                ?? videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint]
                ?? currentVideoURL,
                  FileManager.default.fileExists(atPath: sourceURL.path),
                  let record = VideoOptimizationQueueService.shared.completedRecord(
                    videoURL: sourceURL,
                    satisfying: frameInterpolationTargetFPS(for: screen)
                  ) else {
                continue
            }

            let playbackURL = URL(fileURLWithPath: record.videoPath)
            guard FileManager.default.fileExists(atPath: playbackURL.path) else { continue }
            Task { @MainActor [weak self] in
                await self?.reloadExternalPlayback(
                    on: screen,
                    sourceURL: sourceURL,
                    playbackURL: playbackURL,
                    markAsInterpolated: true,
                    requestID: requestID
                )
            }
        }
    }

    private func reloadExternalPlayback(
        on screen: NSScreen,
        sourceURL: URL,
        playbackURL: URL,
        markAsInterpolated: Bool,
        requestID: String? = nil
    ) async {
        guard externalRenderingActive,
              externalRenderer.isRunning,
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            return
        }

        _ = playbackURL
        _ = markAsInterpolated
        _ = requestID
        if cacheDisplaySwitchIfNeeded(
            videoURL: sourceURL,
            posterURL: posterURL(for: screen),
            muted: isMuted,
            targetScreen: screen
        ) {
            return
        }
        let wasGloballyPaused = isPaused
        let wasScreenPaused = externalPausedScreenIDs.contains(
            screen.wallpaperScreenIdentifier
        )
        do {
            // Route in-place optimization through the same staged replacement
            // transaction as a normal video switch. Directly replacing the
            // child player would discard the old drawable and reintroduce a
            // black flash exactly when the interpolation artifact is loaded.
            try await applyVideoWallpaperViaExternalRenderer(
                from: sourceURL,
                posterURL: posterURL(for: screen),
                muted: isMuted,
                targetScreen: screen,
                usesSharedVideoDecoder: usesSharedVideoDecoder,
                animatedTransition: true,
                forceRebuild: true
            )
            let screenID = screen.wallpaperScreenIdentifier
            if wasGloballyPaused || wasScreenPaused {
                isPaused = wasGloballyPaused
                externalPausedScreenIDs.insert(screenID)
                if let screenIndex = externalScreenIndex(for: screen) {
                    externalRenderer.sendCommandFireAndForget(
                        .pause(screen: screenIndex)
                    )
                }
                showPosterImage(for: screenID)
            }
        } catch {
            AppLogger.error(.wallpaper, "外部视频补帧产物重载失败", metadata: [
                "screenID": screen.wallpaperScreenIdentifier,
                "source": sourceURL.lastPathComponent,
                "playback": playbackURL.lastPathComponent,
                "error": error.localizedDescription
            ])
        }
    }

    func reloadPlaybackAfterInPlaceInterpolation(videoURL: URL) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.reloadInterpolation", ["videoURL": videoURL]); return }

        reloadPlaybackAfterInPlaceReplacement(videoURL: videoURL, markAsInterpolated: true)
    }

    /// Alias used by redownload/restore flows after an in-place source replacement.
    func reloadPlaybackAfterInPlaceOptimization(videoURL: URL) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.reloadOptimization", ["videoURL": videoURL]); return }

        reloadPlaybackAfterInPlaceReplacement(videoURL: videoURL, markAsInterpolated: false)
    }

    private func reloadPlaybackAfterInPlaceReplacement(videoURL: URL, markAsInterpolated: Bool) {
        if externalRenderingActive {
            let requestID = UUID().uuidString
            for screen in externalTargetScreens() {
                let currentSourceURL = videoURLByScreen[screen.wallpaperScreenIdentifier]
                    ?? videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint]
                    ?? currentVideoURL
                guard currentSourceURL?.standardizedFileURL == videoURL.standardizedFileURL else {
                    continue
                }
                Task { @MainActor [weak self] in
                    await self?.reloadExternalPlayback(
                        on: screen,
                        sourceURL: videoURL,
                        playbackURL: videoURL,
                        markAsInterpolated: markAsInterpolated,
                        requestID: requestID
                    )
                }
            }
            return
        }

        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            let currentSourceURL = videoURLByScreen[screenID]
                ?? videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint]
                ?? currentVideoURL
            guard currentSourceURL?.standardizedFileURL == videoURL.standardizedFileURL else {
                continue
            }
            replacePlayerWithInterpolatedVideoIfNeeded(
                screenID: screenID,
                sourceURL: videoURL,
                outputURL: videoURL,
                forceReload: true,
                markAsInterpolated: markAsInterpolated
            )
        }
    }

    private func resetFrameInterpolation(for screenID: String, player: AVQueuePlayer, item: AVPlayerItem) {
        frameInterpolatedPlaybackURLByScreen.removeValue(forKey: screenID)
        item.videoComposition = nil
        for queuedItem in player.items() {
            queuedItem.videoComposition = nil
        }
    }

    private func clearVideoLetterboxState() {
        for task in videoLetterboxAnalysisTasks.values { task.cancel() }
        videoLetterboxAnalysisTasks.removeAll()
        videoLetterboxAnalysisRevisionByScreen.removeAll()
        videoLetterboxContentCrops.removeAll()
        // 修复：清空持久缓存，防止自动切换时无限累积
        videoLetterboxCropCache.removeAll()
        videoLetterboxNoCropCache.removeAll()
    }

    private func clearFrameInterpolationState() {
        for task in frameInterpolationAnalysisTasks.values { task.cancel() }
        frameInterpolationAnalysisTasks.removeAll()
        frameInterpolationDecisionsByScreen.removeAll()
        frameInterpolatedPlaybackURLByScreen.removeAll()
    }

    private func resetVideoLetterboxState(for screenID: String) {
        videoLetterboxAnalysisTasks[screenID]?.cancel()
        videoLetterboxAnalysisTasks.removeValue(forKey: screenID)
        videoLetterboxAnalysisRevisionByScreen.removeValue(forKey: screenID)
        videoLetterboxContentCrops.removeValue(forKey: screenID)
    }

    private func resetFrameInterpolationState(for screenID: String) {
        frameInterpolationAnalysisTasks[screenID]?.cancel()
        frameInterpolationAnalysisTasks.removeValue(forKey: screenID)
        frameInterpolationDecisionsByScreen.removeValue(forKey: screenID)
        frameInterpolatedPlaybackURLByScreen.removeValue(forKey: screenID)
    }

    /// 检测指定屏幕当前是否处于暂停状态。
    func isPaused(on screen: NSScreen) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remotePausedScreenIDs.contains(screen.wallpaperScreenIdentifier) }
        let screenID = screen.wallpaperScreenIdentifier
        if externalRenderingActive {
            return !hasActiveWallpaper(on: screen) || externalIsPaused(screenID: screenID)
        }
        guard let player = players[screenID] else { return true }
        return isPaused
            || nativePausedScreenIDs.contains(screenID)
            || nativePausedScreenFingerprints.contains(screen.wallpaperScreenFingerprint)
            || player.rate == 0
    }

    private func isNativeScreenPaused(_ screenID: String) -> Bool {
        nativePausedScreenIDs.contains(screenID)
    }

    private func shouldPlayNativeVideo(for screenID: String) -> Bool {
        guard !nativePlaybackInterrupted else { return false }
        let isAwaitingResume = players[screenID].map {
            pendingPlaybackResumes[ObjectIdentifier($0)] != nil
        } ?? false
        return !isAwaitingResume && !isPaused && !isNativeScreenPaused(screenID)
    }

    private func shouldPlayNativePlayer(_ player: AVQueuePlayer) -> Bool {
        // 恢复定位尚未完成时，预热/preroll 不得先从 0 放出音频。
        !nativePlaybackInterrupted && pendingPlaybackResumes[ObjectIdentifier(player)] == nil
            && !isPaused
            && screenIDsReferencingPlayer(player).contains {
                !isNativeScreenPaused($0)
            }
    }

    // MARK: - 锁屏处理

    /// 当前是否处于锁屏状态（供 AutoPauseManager 等外部模块查询）
    private(set) var isScreenLocked = false
    private var screensSleeping = false
    private var systemSleeping = false
    private var nativePlaybackInterrupted: Bool {
        isScreenLocked || ((screensSleeping || systemSleeping)
            && DynamicWallpaperAutoPauseManager.shared.displaySleepPolicy == .pause)
    }

    @objc private func handleScreenLocked() {
        // ⚠️ DistributedNotificationCenter 回调不在主线程！必须 dispatch 到主线程
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[VideoWallpaperManager] Screen locked, pausing wallpaper")
            self.isScreenLocked = true
            self.wakePlaybackWatchdogTask?.cancel()
            self.staleScreenLockReconcileTask?.cancel()
            self.pendingWakeRebuildWorkItem?.cancel()
            if self.externalRenderingActive {
                // 外部 renderer 直接订阅统一的锁屏状态文件/分布式通知。
                // 主进程不得再发全局 pause，否则会覆盖 helper 的每屏手动暂停状态。
                self.markExternalRendererSuspended()
                return
            }
            // 锁屏时暂停视频，显示预览图（预览图已设为桌面壁纸）
            for player in self.players.values {
                player.pause()
                player.rate = 0
            }
            // 所有屏幕显示预览图
            for screenID in self.windows.keys {
                self.showPosterImage(for: screenID)
            }
        }
    }

    @objc private func handleScreenUnlocked() {
        // ⚠️ DistributedNotificationCenter 回调不在主线程！必须 dispatch 到主线程
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[VideoWallpaperManager] Screen unlocked, resuming wallpaper")
            self.isScreenLocked = false
            if #available(macOS 26.0, *) {
                self.reconcileExtensionStateAfterUnlock()
                LockScreenWallpaperService.shared.reconcilePlaybackStateAfterWake(
                    source: "videoManagerScreenUnlocked"
                )
            }
            if #available(macOS 26.0, *), self.externalRenderingActive {
                self.scheduleExternalRendererWakeRecovery(
                    reason: "screenUnlocked",
                    reconfigureDisplays: false
                )
            }
            self.resumeNativePlayersAfterUnlock(source: "screenUnlocked")
            self.scheduleWakePlaybackWatchdog(reason: "screenUnlocked")
        }
    }

    /// 解锁 / 锁屏标记复位后的统一恢复入口。
    /// 只负责把「没有被任何暂停原因压住」的屏重新播起来，随后交给
    /// AutoPause 重新施加仍有效的遮挡 / 前台 / 全屏暂停。
    private func resumeNativePlayersAfterUnlock(source: String) {
        AppLogger.debug(.wallpaper, "视频播放恢复入口", metadata: ["source": source])
        guard !isPaused else {
            // 即便全局手动暂停，也要让 AutoPause 重新对齐追踪状态
            DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
            return
        }
        // 启动恢复仍在 seek 时不得绕过闸门从 0 起播。
        guard !players.values.contains(where: {
            pendingPlaybackResumes[ObjectIdentifier($0)] != nil
        }) else { return }
        if externalRenderingActive {
            // helper 会按 systemPlaybackPaused + global/manual pause 合并恢复；
            // 这里再 resumeAll 会错误清掉单屏暂停。
            DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
            return
        }
        for (screenID, player) in players {
            if shouldPlayNativeVideo(for: screenID) {
                playWallpaperPlayer(player, screenID: screenID)
                hidePosterImage(for: screenID)
            }
        }
        // 解锁后会先全量 play；立刻把仍有效的覆盖/前台/全屏暂停重新施加，
        // 避免窗口列表尚未恢复时 AutoPause 误以为桌面已可见。
        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
    }

    func stopWallpaper(for targetScreen: NSScreen? = nil) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.stop", ["targetScreen": targetScreen]); return }

        // 子进程渲染路径
        if externalRenderingActive {
            externalTransitionGeneration &+= 1
            if let targetScreen {
                let screenIdx = externalScreenIndex(for: targetScreen)
                if let screenIdx {
                    externalRenderer.sendCommandFireAndForget(.stop(screen: screenIdx))
                } else {
                    AppLogger.error(.wallpaper, "外部视频单屏停止时目标屏已离线", metadata: [
                        "screenID": targetScreen.wallpaperScreenIdentifier
                    ])
                }
                let sid = targetScreen.wallpaperScreenIdentifier
                externalRequestIDByScreenID.removeValue(forKey: sid)
                externalPresentedScreenIDs.remove(sid)
                externalOwnedScreenIDs.remove(sid)
                externalFirstFrameReadyScreenIDs.remove(sid)
                externalPendingCommitScreenIDs.remove(sid)
                videoURLByScreen.removeValue(forKey: sid)
                videoURLByScreenFingerprint.removeValue(forKey: targetScreen.wallpaperScreenFingerprint)
                videoTargetScreenIDs.remove(sid)
                videoTargetScreenFingerprints.remove(targetScreen.wallpaperScreenFingerprint)
                posterURLByScreen.removeValue(forKey: sid)
                posterURLByScreenFingerprint.removeValue(forKey: targetScreen.wallpaperScreenFingerprint)
                externalPausedScreenIDs.remove(sid)
                externalCropRevisionByScreenID.removeValue(forKey: sid)
                resetVideoLetterboxState(for: sid)
                resetFrameInterpolationState(for: sid)
                clearExternalDisplaySwitchState(
                    for: targetScreen,
                    reason: "stopWallpaper"
                )
                if #available(macOS 26.0, *),
                   let screenNumber = targetScreen.deviceDescription[
                       NSDeviceDescriptionKey("NSScreenNumber")
                   ] as? NSNumber {
                    WallpaperExtensionSocketServer.shared.unregisterDisplayVideo(
                        displayID: screenNumber.uint32Value
                    )
                }

                // 子进程是多屏共享 daemon；单屏提交后只移除该屏状态。
                // 最后一块屏才允许关闭 daemon，避免副屏视频被交接路径误杀。
                if videoTargetScreenIDs.isEmpty && videoTargetScreenFingerprints.isEmpty {
                    cancelExternalRendererRestart()
                    externalRenderer.sendCommandFireAndForget(.stop(screen: nil))
                    externalRenderer.stopDaemon()
                    externalRenderingActive = false
                    currentVideoURL = nil
                    currentPosterURL = nil
                    isPaused = false
                    externalPausedScreenIDs.removeAll()
                    externalRequestIDByScreenID.removeAll()
                    externalPresentedScreenIDs.removeAll()
                    externalOwnedScreenIDs.removeAll()
                    externalFirstFrameReadyScreenIDs.removeAll()
                    externalPendingCommitScreenIDs.removeAll()
                    externalCropRevisionByScreenID.removeAll()
                    if #available(macOS 26.0, *), !isLockScreenEnabled {
                        LockScreenWallpaperService.shared.clearMirroringSourceCache()
                    }
                } else {
                    lastAppliedScreenConfigurations =
                        currentTargetScreenConfigurations()
                }
            } else {
                clearExternalDisplaySwitchState(
                    for: nil,
                    reason: "stopWallpaper"
                )
                cancelExternalRendererRestart()
                externalRenderer.sendCommandFireAndForget(.stop(screen: nil))
                externalRenderer.stopDaemon()
                externalRenderingActive = false
                currentVideoURL = nil
                currentPosterURL = nil
                posterURLByScreen.removeAll()
                posterURLByScreenFingerprint.removeAll()
                videoURLByScreen.removeAll()
                videoURLByScreenFingerprint.removeAll()
                isPaused = false
                videoTargetScreenIDs = []
                videoTargetScreenFingerprints = []
                externalPausedScreenIDs.removeAll()
                externalFirstFrameReadyScreenIDs.removeAll()
                externalRequestIDByScreenID.removeAll()
                externalPresentedScreenIDs.removeAll()
                externalOwnedScreenIDs.removeAll()
                externalPendingCommitScreenIDs.removeAll()
                externalCropRevisionByScreenID.removeAll()
                clearVideoLetterboxState()
                clearFrameInterpolationState()
                if #available(macOS 26.0, *), !isLockScreenEnabled {
                    LockScreenWallpaperService.shared.clearMirroringSourceCache()
                }
            }
            wallpaperChangeCount &+= 1
            persistState()
            syncCurrentVideoURL()
            if !externalRenderingActive {
                deactivateAudioSession()
            }
            return
        }

        guard let targetScreen = targetScreen else {
            // 全局停止（原有逻辑）
            WallpaperEngineXBridge.shared.ensureStoppedForNonCLIWallpaper()

            // macOS 26+：仅当用户未启用动态锁屏时才清空帧源映射。
            // 使用持久化设置 isLockScreenEnabled 而非 isLockScreenMirroringActive，
            // 因为后者在桌面场景（屏幕未锁定）下始终为 false。
            if #available(macOS 26.0, *) {
                if !isLockScreenEnabled {
                    LockScreenWallpaperService.shared.clearMirroringSourceCache()
                }
            }

            teardownAllWindows()
            // 对称关闭静态图 overlay（保持久化，便于用户再次开启时恢复，与 stopWallpaper 保留 video 状态语义一致）
            StaticImageWallpaperOverlayManager.shared.hideAll()
            currentVideoURL = nil
            currentPosterURL = nil
            posterURLByScreen.removeAll()
            posterURLByScreenFingerprint.removeAll()
            videoURLByScreen.removeAll()
            videoURLByScreenFingerprint.removeAll()
            isPaused = false
            nativePausedScreenIDs.removeAll()
            nativePausedScreenFingerprints.removeAll()
            videoTargetScreenIDs = []
            videoTargetScreenFingerprints = []
            discardOriginalWallpaperSnapshot()
            syncCurrentVideoURL()
            // 停止所有壁纸 → 停用音频会话，释放音频设备
            deactivateAudioSession()
            // 不删除保存的状态，以便下次可以恢复
            return
        }

        // 单屏停止：只拆掉该屏幕的视频层，不回退到旧静态壁纸
        let screenID = targetScreen.wallpaperScreenIdentifier
        let screenFingerprint = targetScreen.wallpaperScreenFingerprint
        nativePausedScreenIDs.remove(screenID)
        nativePausedScreenFingerprints.remove(screenFingerprint)
        // 对称关闭该屏静态图 overlay（保持久化，便于再次开启时恢复）
        StaticImageWallpaperOverlayManager.shared.hide(for: targetScreen)

        // 锁屏镜像实例活跃时，也只需要清理该屏帧源追踪；动态锁屏开启时不能回退到静态 poster。
        if isLockScreenExtensionActive {
            videoTargetScreenIDs.remove(screenID)
            videoTargetScreenFingerprints.remove(screenFingerprint)
            videoURLByScreen.removeValue(forKey: screenID)
            videoURLByScreenFingerprint.removeValue(forKey: screenFingerprint)
            if let posterURL = posterURLByScreen.removeValue(forKey: screenID) {
                if shouldSkipStaticPosterForDynamicLockScreen {
                    print("[VideoWallpaperManager] 🔒 动态锁屏已启用，停止单屏时跳过静态 poster 回退")
                } else {
                    setPosterAsDesktopWallpaper(posterURL, targetScreen: targetScreen)
                }
            }
            posterURLByScreenFingerprint.removeValue(forKey: screenFingerprint)

            if videoURLByScreen.isEmpty {
                // 所有屏幕都停止了；仅在动态锁屏关闭时清空锁屏镜像帧源映射。
                if #available(macOS 26.0, *) {
                    if !isLockScreenEnabled {
                        LockScreenWallpaperService.shared.clearMirroringSourceCache()
                    }
                }
                currentVideoURL = nil
                currentPosterURL = nil
                isPaused = false
                nativePausedScreenIDs.removeAll()
                nativePausedScreenFingerprints.removeAll()
                videoTargetScreenIDs = []
                videoTargetScreenFingerprints = []
            }
            persistState()
            syncCurrentVideoURL()
            return
        }

        guard windows[screenID] != nil || players[screenID] != nil else {
            // 该屏幕没有视频壁纸在播放，无需操作
            return
        }

        teardownWindow(for: screenID)
        videoTargetScreenIDs.remove(screenID)
        videoTargetScreenFingerprints.remove(screenFingerprint)
        posterURLByScreen.removeValue(forKey: screenID)
        posterURLByScreenFingerprint.removeValue(forKey: screenFingerprint)
        videoURLByScreen.removeValue(forKey: screenID)
        videoURLByScreenFingerprint.removeValue(forKey: screenFingerprint)
        discardOriginalWallpaperSnapshot()

        if players.isEmpty {
            currentVideoURL = nil
            currentPosterURL = nil
            posterURLByScreen.removeAll()
            posterURLByScreenFingerprint.removeAll()
            videoURLByScreen.removeAll()
            videoURLByScreenFingerprint.removeAll()
            isPaused = false
            videoTargetScreenIDs = []
            videoTargetScreenFingerprints = []
            WallpaperEngineXBridge.shared.ensureStoppedForNonCLIWallpaper()
            // 最后一块屏停止 → 停用音频会话，释放音频设备，防止 macOS 因本 App 残留音频会话而自动连接蓝牙设备
            deactivateAudioSession()
        } else {
            lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
        }
        if #available(macOS 26.0, *),
           let screenNumber = targetScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            WallpaperExtensionSocketServer.shared.unregisterDisplayVideo(displayID: screenNumber.uint32Value)
        }
        syncCurrentVideoURL()
    }

    /// 应用退出前调用：只清理视频窗口和播放器，不回退到旧静态壁纸。
    /// 与 `stopWallpaper()` 不同，此方法不清理保存的状态（`stateKey`），下次启动仍可恢复视频壁纸。
    func prepareForAppTermination() {
        guard BackgroundRuntimeRole.isHelper else { return }
        isTerminating = true
        wakePlaybackWatchdogTask?.cancel()
        capturePlaybackPositions()
        invalidateResumePositionTimer()
        cancelSavedPlaybackPositionRestore()
        globalTransitionGeneration &+= 1
        externalTransitionGeneration &+= 1
        cancelPendingGlobalVideoTransition(reason: "processTermination")
        invalidateExternalPlaybackControl(reason: "processTermination")

        // Do this before checking manager state. A stale/untracked helper can
        // still be visible even when the in-memory wallpaper state is empty.
        externalRenderer.terminateAllChildRenderersForAppTermination()
        guard hasActiveVideoWallpaper else { return }

        // 子进程渲染路径：停止子进程并保留持久化状态
        invalidateResumePositionTimer()
        if externalRenderingActive {
            externalTransitionGeneration &+= 1
            cancelExternalRendererRestart()
            clearExternalDisplaySwitchState(
                for: nil,
                reason: "appTermination"
            )
            discardOriginalWallpaperSnapshot()
            posterTasks.values.forEach { $0.cancel() }
            posterTasks.removeAll()

            // 退出前为每个目标屏写 poster 到系统桌面
            if !shouldSkipStaticPosterForDynamicLockScreen {
                for screen in screensForVideoWallpaperTargets() {
                    if let posterURL = posterURL(for: screen) {
                        applyPosterAsDesktopWallpaperSync(posterURL, targetScreen: screen)
                    }
                }
            }

            externalRenderer.stopDaemon()
            externalRenderingActive = false
            externalFirstFrameReadyScreenIDs.removeAll()
            externalRequestIDByScreenID.removeAll()
            externalPresentedScreenIDs.removeAll()
            externalOwnedScreenIDs.removeAll()
            externalPendingCommitScreenIDs.removeAll()
            externalCropRevisionByScreenID.removeAll()
            persistState()
            return
        }

        discardOriginalWallpaperSnapshot()
        posterTasks.values.forEach { $0.cancel() }
        posterTasks.removeAll()

        // 退出前为每个目标屏幕持久化其 poster。动态锁屏启用时跳过，避免覆盖锁屏实例选择。
        if shouldSkipStaticPosterForDynamicLockScreen {
            print("[VideoWallpaperManager] 🔒 动态锁屏已启用，退出前跳过静态 poster 写入")
        } else {
            for screen in screensForVideoWallpaperTargets() {
                if let posterURL = posterURL(for: screen) {
                    applyPosterAsDesktopWallpaperSync(posterURL, targetScreen: screen)
                }
            }
        }

        // 同步清理窗口和播放器（应用即将退出，不需要延迟释放）
        pendingPlayerCleanups.cancelAll()
        pendingWindowCleanups.cancelAll()
        // 清理启动淡入相关的 observer 和 timeout
        playerItemObservers.values.forEach { $0.invalidate() }
        playerItemObservers.removeAll()
        playerItemObserverTokens.removeAll()
        fadeInTimeouts.values.forEach { $0.cancel() }
        fadeInTimeouts.removeAll()
        // 清理播放结束观察者（播完即换模式）
        for observer in playbackEndObservers.values {
            NotificationCenter.default.removeObserver(observer)
        }
        playbackEndObservers.removeAll()
        onEndModeScreens.removeAll()

        for window in windows.values {
            if let contentView = window.contentView as? WallpaperVideoContainerView {
                contentView.cancelPlayerTransitionIfNeeded()
                contentView.attachPlayer(nil)
            }
            window.contentView = nil
            window.orderOut(nil)
        }
        for looper in loopers.values {
            looper.disableLooping()
        }
        // 共享解码时多屏指向同一 AVQueuePlayer，按实例去重后再 pause/removeAllItems。
        var uniquePlayers: [AVQueuePlayer] = []
        var seenPlayerIDs = Set<ObjectIdentifier>()
        for player in players.values {
            let id = ObjectIdentifier(player)
            guard seenPlayerIDs.insert(id).inserted else { continue }
            uniquePlayers.append(player)
        }
        for player in uniquePlayers {
            player.pause()
            player.removeAllItems()
        }
        windows.removeAll()
        windowFingerprintByScreenID.removeAll()
        players.removeAll()
        presentedVideoScreenIDs.removeAll()
        loopers.removeAll()
        sharedFollowerAttachmentTasks.values.forEach { $0.cancel() }
        sharedFollowerAttachmentTasks.removeAll()
        pendingSharedFollowerScreenIDsByPlayerID.removeAll()
        anchoredVideoPathByPlayerID.removeAll()
        sourceVideoItemByPlayerID.removeAll()
        sharedVideoLooper?.disableLooping()
        sharedVideoLooper = nil
        sharedVideoItem = nil
        sharedVideoPlayer = nil
        usesSharedVideoDecoder = false
        videoSizes.removeAll()
        clearVideoLetterboxState()
        clearFrameInterpolationState()
        lastAppliedScreenConfigurations.removeAll()
    }

    /// 仅拆掉本机 AVPlayer 视频壁纸，**不**调用 `WallpaperEngineXBridge.stopWallpaper()`。
    /// 在即将通过 CLI 设置 scene / web 等 WE 壁纸前调用，否则会误停 CLI 且把 `isControllingExternalEngine` 清掉，菜单栏暂停恢复会走错视频分支。
    /// - Parameter caller: 调用方函数名（默认参数在调用点取值），用于在日志中
    ///   定位反复空转重试的实际来源。
    func stopNativeVideoWallpaperOnly(for targetScreen: NSScreen? = nil, caller: String = #function) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.stopNative", ["screen": targetScreen]); return }

        AppLogger.error(.wallpaper, "stopNativeVideoWallpaperOnly", metadata: [
            "targetScreen": targetScreen?.localizedName ?? "nil(全部)",
            "windows": windows.count,
            "players": players.count,
            "isLockScreenExtensionActive": isLockScreenExtensionActive,
            "caller": caller
        ])
        // 子进程渲染路径：只停止子进程，不触发 WallpaperEngineXBridge 链式停止
        if externalRenderingActive {
            externalTransitionGeneration &+= 1
            if let targetScreen {
                let screenIdx = externalScreenIndex(for: targetScreen)
                if let screenIdx {
                    externalRenderer.sendCommandFireAndForget(.stop(screen: screenIdx))
                } else {
                    AppLogger.error(.wallpaper, "外部视频 stop-only 目标屏已离线", metadata: [
                        "screenID": targetScreen.wallpaperScreenIdentifier
                    ])
                }
                let screenID = targetScreen.wallpaperScreenIdentifier
                posterTasks[screenID]?.cancel()
                posterTasks.removeValue(forKey: screenID)
                externalRequestIDByScreenID.removeValue(forKey: screenID)
                externalPresentedScreenIDs.remove(screenID)
                externalOwnedScreenIDs.remove(screenID)
                externalFirstFrameReadyScreenIDs.remove(screenID)
                externalPendingCommitScreenIDs.remove(screenID)
                videoTargetScreenIDs.remove(screenID)
                videoTargetScreenFingerprints.remove(targetScreen.wallpaperScreenFingerprint)
                videoURLByScreen.removeValue(forKey: screenID)
                videoURLByScreenFingerprint.removeValue(forKey: targetScreen.wallpaperScreenFingerprint)
                posterURLByScreen.removeValue(forKey: screenID)
                posterURLByScreenFingerprint.removeValue(forKey: targetScreen.wallpaperScreenFingerprint)
                externalPausedScreenIDs.remove(screenID)
                externalCropRevisionByScreenID.removeValue(forKey: screenID)
                resetVideoLetterboxState(for: screenID)
                resetFrameInterpolationState(for: screenID)
                clearExternalDisplaySwitchState(
                    for: targetScreen,
                    reason: "stopNativeVideoWallpaperOnly"
                )
                if #available(macOS 26.0, *),
                   let screenNumber = targetScreen.deviceDescription[
                       NSDeviceDescriptionKey("NSScreenNumber")
                   ] as? NSNumber {
                    WallpaperExtensionSocketServer.shared.unregisterDisplayVideo(
                        displayID: screenNumber.uint32Value
                    )
                }

                if videoTargetScreenIDs.isEmpty && videoTargetScreenFingerprints.isEmpty {
                    cancelExternalRendererRestart()
                    externalRenderer.sendCommandFireAndForget(.stop(screen: nil))
                    externalRenderer.stopDaemon()
                    externalRenderingActive = false
                    currentVideoURL = nil
                    currentPosterURL = nil
                    isPaused = false
                    externalPausedScreenIDs.removeAll()
                    externalRequestIDByScreenID.removeAll()
                    externalPresentedScreenIDs.removeAll()
                    externalOwnedScreenIDs.removeAll()
                    externalPendingCommitScreenIDs.removeAll()
                    externalFirstFrameReadyScreenIDs.removeAll()
                    externalCropRevisionByScreenID.removeAll()
                    defaults.removeObject(forKey: stateKey)
                    if #available(macOS 26.0, *), !isLockScreenEnabled {
                        LockScreenWallpaperService.shared.clearMirroringSourceCache()
                    }
                    deactivateAudioSession()
                } else {
                    syncCurrentVideoURL()
                    currentPosterURL = posterURLByScreen.values.first
                        ?? posterURLByScreenFingerprint.values.first
                    persistState()
                }
            } else {
                clearExternalDisplaySwitchState(
                    for: nil,
                    reason: "stopNativeVideoWallpaperOnly"
                )
                posterTasks.values.forEach { $0.cancel() }
                posterTasks.removeAll()
                cancelExternalRendererRestart()
                externalRenderer.sendCommandFireAndForget(.stop(screen: nil))
                externalRenderer.stopDaemon()
                externalRenderingActive = false
                currentVideoURL = nil
                currentPosterURL = nil
                posterURLByScreen.removeAll()
                posterURLByScreenFingerprint.removeAll()
                videoURLByScreen.removeAll()
                videoURLByScreenFingerprint.removeAll()
                videoTargetScreenIDs.removeAll()
                videoTargetScreenFingerprints.removeAll()
                nativePausedScreenIDs.removeAll()
                nativePausedScreenFingerprints.removeAll()
                externalPausedScreenIDs.removeAll()
                externalFirstFrameReadyScreenIDs.removeAll()
                externalRequestIDByScreenID.removeAll()
                externalPresentedScreenIDs.removeAll()
                externalOwnedScreenIDs.removeAll()
                externalPendingCommitScreenIDs.removeAll()
                externalCropRevisionByScreenID.removeAll()
                isPaused = false
                defaults.removeObject(forKey: stateKey)
                if #available(macOS 26.0, *), !isLockScreenEnabled {
                    LockScreenWallpaperService.shared.clearMirroringSourceCache()
                }
                clearVideoLetterboxState()
                clearFrameInterpolationState()
                deactivateAudioSession()
            }
            wallpaperChangeCount &+= 1
            persistState()
            syncCurrentVideoURL()
            return
        }
        guard let targetScreen = targetScreen else {
            // 全局停止（原有逻辑）
            teardownAllWindows()
            currentVideoURL = nil
            wallpaperChangeCount &+= 1
            currentPosterURL = nil
            posterURLByScreen.removeAll()
            posterURLByScreenFingerprint.removeAll()
            videoURLByScreen.removeAll()
            videoURLByScreenFingerprint.removeAll()
            isPaused = false
            videoTargetScreenIDs = []
            videoTargetScreenFingerprints = []
            discardOriginalWallpaperSnapshot()
            defaults.removeObject(forKey: stateKey)
            syncCurrentVideoURL()
            // macOS 26+：仅当用户未启用动态锁屏时才清空锁屏镜像帧源缓存。
            // 使用持久化设置 isLockScreenEnabled 而非 isLockScreenMirroringActive，
            // 因为后者在桌面场景（屏幕未锁定）下始终为 false。
            if #available(macOS 26.0, *) {
                if !isLockScreenEnabled {
                    LockScreenWallpaperService.shared.clearMirroringSourceCache()
                }
            }
            // 停止所有本机视频壁纸 → 停用音频会话，释放音频设备，防止 macOS 因本 App 残留音频会话而自动连接蓝牙设备
            deactivateAudioSession()
            return
        }

        // 单屏停止：只拆掉该屏幕的视频层，不回退到旧静态壁纸。
        // 注意：即使锁屏镜像扩展活跃，桌面 AVPlayer 窗口仍可能存在，
        // 切到 web/scene 时必须一并拆除，否则会出现「web 已切上、视频层还在渲染」。
        let screenID = targetScreen.wallpaperScreenIdentifier
        let screenFingerprint = targetScreen.wallpaperScreenFingerprint
        // 记录调用前的归属信号：正常 no-op（该屏本来没有视频层）与
        //「状态已被别处清掉、窗口仍残留」必须能在日志里区分，否则整份
        // 日志里 2000+ 条 teardownKey=none 无法判断哪条是真问题。
        let targetHadOwnedLayer = windows[screenID] != nil
            || players[screenID] != nil
            || videoTargetScreenIDs.contains(screenID)
            || videoTargetScreenFingerprints.contains(screenFingerprint)
        nativePausedScreenIDs.remove(screenID)
        nativePausedScreenFingerprints.remove(screenFingerprint)

        // 取消该屏尚未应用的切换队列、poster 任务与补帧任务，避免 stop 后异步回调把视频窗重建回来。
        pendingDisplaySwitches.removeValue(forKey: screenID)
        if activeDisplaySwitchScreenID == screenID {
            releaseDisplaySwitchGate(screenID: screenID, reason: "stopNativeOnly")
        }
        posterTasks[screenID]?.cancel()
        posterTasks.removeValue(forKey: screenID)
        resetFrameInterpolationState(for: screenID)

        // 先收敛贴在该屏上、键已失配的旧窗口（睡眠唤醒重编号残留），
        // 否则下面的 teardownKey 解析不到它们（fingerprint 兜底要求旧键
        // 仍能解析到当前屏），视频层会残留在当前壁纸之上。
        reconcileMisKeyedVideoWindows(for: [targetScreen])

        // Position-tolerant fingerprints are safe only when the current
        // topology has one candidate. Two identical no-serial displays share
        // the same stable fingerprint, so never let that fallback cross-wire
        // their windows.
        let storedFingerprintMatchesTarget: (String) -> Bool = { storedFingerprint in
            guard WallpaperScreenIdentity.fingerprintsMatch(storedFingerprint, screenFingerprint) else {
                return false
            }
            if storedFingerprint == screenFingerprint { return true }
            let candidates = NSScreen.screens.filter {
                WallpaperScreenIdentity.fingerprintsMatch(
                    $0.wallpaperScreenFingerprint,
                    screenFingerprint
                )
            }
            return candidates.count == 1
        }

        // 兼容 screenID 变化：按创建时的物理 fingerprint 找回旧 key 上的
        // 窗口/播放器。WindowServer 可能把旧 ID 重新分给另一块屏，因此不能
        // 先信任 windows[screenID]；只有没有任何物理匹配时才使用当前 ID 兜底。
        let windowKey = windows.keys.first(where: { key in
            guard let storedFingerprint = windowFingerprintByScreenID[key] else { return false }
            return storedFingerprintMatchesTarget(storedFingerprint)
        }) ?? windows.keys.first(where: { key in
            guard let currentScreenFingerprint = NSScreen.screens.first(where: {
                $0.wallpaperScreenIdentifier == key
            })?.wallpaperScreenFingerprint else { return false }
            return WallpaperScreenIdentity.fingerprintsMatch(currentScreenFingerprint, screenFingerprint)
        }) ?? (windows[screenID] != nil ? screenID : nil)
        let playerKey = players.keys.first(where: { key in
            guard let storedFingerprint = windowFingerprintByScreenID[key] else { return false }
            return storedFingerprintMatchesTarget(storedFingerprint)
        }) ?? players.keys.first(where: { key in
            guard let currentScreenFingerprint = NSScreen.screens.first(where: {
                $0.wallpaperScreenIdentifier == key
            })?.wallpaperScreenFingerprint else { return false }
            return WallpaperScreenIdentity.fingerprintsMatch(currentScreenFingerprint, screenFingerprint)
        }) ?? (players[screenID] != nil ? screenID : nil)
        let teardownKey = windowKey ?? playerKey

        if let teardownKey {
            teardownWindow(for: teardownKey)
        } else if windows[screenID] != nil || players[screenID] != nil {
            teardownWindow(for: screenID)
        } else {
            // 终极兜底：键与 fingerprint 双双失配（睡眠唤醒互换编号、无序列号同型号
            // 双屏位置指纹漂移）时，按 WindowServer 实时宿主屏认领窗口——物理贴在
            // 目标屏上的视频层就是该屏的壁纸层，键写的是谁不再重要。旧键若恰好落在
            // 另一块仍存活的屏 ID 上，reconcile 会按「宁丢不换」跳过，只有 stopNative
            // 自带明确的「拆掉该屏视频」意图，可以安全越过该守卫。
            let hostMatchedKeys = windows.compactMap { (key, window) -> String? in
                guard let hostScreen = window.screen,
                      hostScreen === targetScreen || hostScreen.wallpaperScreenIdentifier == screenID
                else { return nil }
                return key
            }
            if !hostMatchedKeys.isEmpty {
                AppLogger.error(.wallpaper, "stopNativeVideoWallpaperOnly 按实时宿主屏认领失配视频窗口", metadata: [
                    "screenID": screenID,
                    "fingerprint": screenFingerprint,
                    "hostMatchedKeys": hostMatchedKeys.joined(separator: ","),
                    "survivingWindowKeys": windows.keys.sorted().joined(separator: ",")
                ])
                for key in hostMatchedKeys {
                    teardownWindow(for: key)
                    videoURLByScreen.removeValue(forKey: key)
                    posterURLByScreen.removeValue(forKey: key)
                    volumeByScreen.removeValue(forKey: key)
                    nativePausedScreenIDs.remove(key)
                    videoTargetScreenIDs.remove(key)
                    onEndModeScreens.remove(key)
                }
            } else {
                // 孤儿视频窗认领：键与 fingerprint 双失配、窗口也未贴在任何当前
                // 在线屏上（宿主屏已消失/重编号，window.screen 为 nil 或 CGDisplay
                // 已不在 NSScreen.screens）。这类窗口永远不可见却会让
                // remainingWindows>1 残留盖屏，必须直接拆除，避免无限空转。
                let onlineDisplayIDs = Set(
                    NSScreen.screens.compactMap {
                        $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                    }.map(\.uint32Value)
                )
                let orphanWindowKeys = windows.compactMap { (key, window) -> String? in
                    guard let hostScreen = window.screen else { return key }
                    guard let displayNumber = hostScreen
                        .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                          !onlineDisplayIDs.contains(displayNumber.uint32Value) else { return nil }
                    return key
                }
                if !orphanWindowKeys.isEmpty {
                    AppLogger.error(.wallpaper, "stopNativeVideoWallpaperOnly 拆除宿主屏已消失的孤儿视频窗口", metadata: [
                        "screenID": screenID,
                        "fingerprint": screenFingerprint,
                        "orphanKeys": orphanWindowKeys.sorted().joined(separator: ",")
                    ])
                    for key in orphanWindowKeys {
                        teardownWindow(for: key)
                        videoURLByScreen.removeValue(forKey: key)
                        posterURLByScreen.removeValue(forKey: key)
                        volumeByScreen.removeValue(forKey: key)
                        nativePausedScreenIDs.remove(key)
                        videoTargetScreenIDs.remove(key)
                        onEndModeScreens.remove(key)
                    }
                } else if videoTargetScreenIDs.contains(screenID)
                            || videoTargetScreenFingerprints.contains(screenFingerprint) {
                    // 状态认为该屏仍有视频，但窗口/播放器键已不可达——不暴露就永远拆不掉，
                    // 上层重试会无限空转。打点留存活键，供日志定位。
                    AppLogger.error(.wallpaper, "stopNativeVideoWallpaperOnly 空转：状态认为该屏有视频但窗口键不可达", metadata: [
                        "screenID": screenID,
                        "fingerprint": screenFingerprint,
                        "survivingWindowKeys": windows.keys.sorted().joined(separator: ","),
                        "survivingPlayerKeys": players.keys.sorted().joined(separator: ",")
                    ])
                }
            }
        }

        videoTargetScreenIDs.remove(screenID)
        videoTargetScreenFingerprints.remove(screenFingerprint)
        posterURLByScreen.removeValue(forKey: screenID)
        posterURLByScreenFingerprint.removeValue(forKey: screenFingerprint)
        videoURLByScreen.removeValue(forKey: screenID)
        videoURLByScreenFingerprint.removeValue(forKey: screenFingerprint)
        // 清理可能残留的旧 screenID 映射
        if let windowKey, windowKey != screenID {
            videoTargetScreenIDs.remove(windowKey)
            videoURLByScreen.removeValue(forKey: windowKey)
            posterURLByScreen.removeValue(forKey: windowKey)
            nativePausedScreenIDs.remove(windowKey)
        }
        discardOriginalWallpaperSnapshot()

        if players.isEmpty {
            currentVideoURL = nil
            currentPosterURL = nil
            posterURLByScreen.removeAll()
            posterURLByScreenFingerprint.removeAll()
            videoURLByScreen.removeAll()
            videoURLByScreenFingerprint.removeAll()
            isPaused = false
            nativePausedScreenIDs.removeAll()
            nativePausedScreenFingerprints.removeAll()
            videoTargetScreenIDs = []
            videoTargetScreenFingerprints = []
            defaults.removeObject(forKey: stateKey)
            deactivateAudioSession()
        } else {
            lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
            persistState()
        }
        if #available(macOS 26.0, *),
           let screenNumber = targetScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            WallpaperExtensionSocketServer.shared.unregisterDisplayVideo(displayID: screenNumber.uint32Value)
            if !isLockScreenEnabled {
                // 动态锁屏关闭时，切走视频也清掉该屏镜像源，避免扩展继续推旧帧
                // （动态锁屏开启时保留实例映射，由 LockScreenWallpaperService 自己管理）
            }
        }
        wallpaperChangeCount &+= 1
        syncCurrentVideoURL()
        let survivingHostScreens = windows.keys.sorted().compactMap { key -> String? in
            guard let window = windows[key] else { return nil }
            guard let host = window.screen else { return "\(key)=nil" }
            return "\(key)=\(host.wallpaperScreenIdentifier)"
        }.joined(separator: ",")
        // 状态已被别处清掉、但窗口仍贴在不属于任何在线屏上：这是降级到
        // debug 会漏掉的唯一一类真残留，必须继续按 error 记。
        let unownedResidualWindow = windows.values.contains { window in
            guard let host = window.screen else { return true }
            return !NSScreen.screens.contains { $0.wallpaperScreenIdentifier == host.wallpaperScreenIdentifier }
        }
        let teardownMetadata: [String: Any] = [
            "screenID": screenID,
            "teardownKey": teardownKey ?? "none",
            "targetHadOwnedLayer": targetHadOwnedLayer,
            "survivingHostScreens": survivingHostScreens,
            "remainingWindows": windows.count,
            "remainingPlayers": players.count
        ]
        if teardownKey != nil || targetHadOwnedLayer || unownedResidualWindow {
            AppLogger.error(.wallpaper, "stopNativeVideoWallpaperOnly done", metadata: teardownMetadata)
        } else {
            // 该屏本来就没有视频层：apply 前的例行 stop 不必进诊断导出。
            AppLogger.debug(.wallpaper, "stopNativeVideoWallpaperOnly no-op", metadata: teardownMetadata)
        }
    }

    private func retainPlayersTemporarily(_ retainedPlayers: [AVQueuePlayer]) {
        guard !retainedPlayers.isEmpty else { return }

        // 入队前再冲一次 item，尽量让 VTDecoder 会话在延迟窗口内开始 teardown。
        for player in retainedPlayers {
            player.pause()
            player.rate = 0
            player.removeAllItems()
            player.replaceCurrentItem(with: nil)
        }

        pendingPlayerCleanups.retain(retainedPlayers, for: delayedCleanupRetention) { retainedPlayers in
            // 延迟到期：最后一次清空，再丢弃强引用，让 AVFoundation 真正释放解码会话。
            for player in retainedPlayers {
                player.pause()
                player.rate = 0
                player.removeAllItems()
                player.replaceCurrentItem(with: nil)
            }
        }
    }

    /// 从所有视频窗（含 crossfade 过渡层）断开对指定 player 的 layer 引用。
    private func detachPlayerFromAllLayers(_ player: AVQueuePlayer) {
        for window in windows.values {
            guard let contentView = window.contentView as? WallpaperVideoContainerView else { continue }
            contentView.detach(player: player)
        }
    }

    /// 彻底拆掉一条不再被任何屏引用的解码管线（looper + items + layer）。
    /// 用于切换壁纸时避免 VTDecoderXPCService 随每次设置累积。
    private func disposePlayerPipeline(_ player: AVQueuePlayer, looper: AVPlayerLooper? = nil) {
        let playerID = ObjectIdentifier(player)
        sharedFollowerAttachmentTasks.removeValue(forKey: playerID)?.cancel()
        pendingSharedFollowerScreenIDsByPlayerID.removeValue(forKey: playerID)
        detachPlayerFromAllLayers(player)
        looper?.disableLooping()
        if player === sharedVideoPlayer {
            sharedVideoLooper?.disableLooping()
            sharedVideoLooper = nil
            sharedVideoItem = nil
            sharedVideoPlayer = nil
            if players.isEmpty {
                usesSharedVideoDecoder = false
            }
        }
        player.pause()
        player.rate = 0
        // looper 可能还往 queue 里插 item：先 disable 再清队列。
        player.removeAllItems()
        player.replaceCurrentItem(with: nil)
        anchoredVideoPathByPlayerID.removeValue(forKey: playerID)
        sourceVideoItemByPlayerID.removeValue(forKey: playerID)
        transitionRetentionStartedAt.removeValue(forKey: playerID)
        playerLeakAuditEntries.removeValue(forKey: playerID)
        stopPlayerLeakAuditTimerIfIdle()
        retainPlayersTemporarily([player])
    }

    /// 扫掉 maps 里已不存在、但 layer/延迟队列可能仍间接拖住的脏 player。
    /// 仅保留 `players` 字典中仍被引用的实例。
    private func purgeOrphanedVideoPlayers(reason: String) {
        var live = Set<ObjectIdentifier>()
        for player in players.values {
            live.insert(ObjectIdentifier(player))
        }
        if let sharedVideoPlayer {
            live.insert(ObjectIdentifier(sharedVideoPlayer))
        }
        if let pendingGlobalTransitionPlayer {
            live.insert(ObjectIdentifier(pendingGlobalTransitionPlayer))
        }
        live.formUnion(transitionRetainedPlayers.keys)

        // 过渡层若仍挂着已不在 map 里的 player，强制摘掉。
        for window in windows.values {
            guard let contentView = window.contentView as? WallpaperVideoContainerView else { continue }
            contentView.purgeDetachedPlayers(keeping: live)
        }

        // 延迟队列里可能积压多次切换留下的 player；只保留仍 live 的引用已无意义，
        // 这里不 cancel 全部 cleanup（避免破坏 0.5s SIGSEGV 防护），仅打日志便于确认。
        if !pendingPlayerCleanups.isEmpty {
            NSLog("[VideoWallpaperManager] purgeOrphanedVideoPlayers(\(reason)): pendingCleanups=\(pendingPlayerCleanups.count) livePlayers=\(live.count)")
        }
    }

    // MARK: - 播放器泄漏审计

    private func registerPlayerForLeakAudit(_ player: AVQueuePlayer, looper: AVPlayerLooper?) {
        playerLeakAuditEntries[ObjectIdentifier(player)] = LeakAuditEntry(
            player: player, looper: looper, createdAt: Date(), hammerAttempted: false)
        startPlayerLeakAuditTimerIfNeeded()
    }

    private func startPlayerLeakAuditTimerIfNeeded() {
        guard playerLeakAuditTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + playerLeakAuditInterval, repeating: playerLeakAuditInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.runPlayerLeakAudit()
        }
        timer.resume()
        playerLeakAuditTimer = timer
    }

    private func stopPlayerLeakAuditTimerIfIdle() {
        playerLeakAuditEntries = playerLeakAuditEntries.filter { $0.value.player != nil }
        guard playerLeakAuditEntries.isEmpty, transitionRetainedPlayers.isEmpty else { return }
        playerLeakAuditTimer?.cancel()
        playerLeakAuditTimer = nil
    }

    /// 仍被任何机制合法持有的管线：正牌引用、共享解码、待交接、转场保留。
    private func liveLeakAuditPlayerIDs() -> Set<ObjectIdentifier> {
        var live = Set<ObjectIdentifier>()
        for player in players.values { live.insert(ObjectIdentifier(player)) }
        for window in windows.values {
            if let container = window.contentView as? WallpaperVideoContainerView,
               let visiblePlayer = container.playerLayer.player as? AVQueuePlayer {
                live.insert(ObjectIdentifier(visiblePlayer))
            }
        }
        if let sharedVideoPlayer { live.insert(ObjectIdentifier(sharedVideoPlayer)) }
        if let pendingGlobalTransitionPlayer { live.insert(ObjectIdentifier(pendingGlobalTransitionPlayer)) }
        for player in transitionRetainedPlayers.values { live.insert(ObjectIdentifier(player)) }
        return live
    }

    private func runPlayerLeakAudit() {
        defer { stopPlayerLeakAuditTimerIfIdle() }
        let now = Date()

        // 1. 转场保留超龄：正常几秒内解除；超龄说明 endPlayerTransitionRetention
        //    被交叠切换作废了，这条保留会永久钉住旧管线，必须强制解除。
        //    遍历用快照：循环内的 endPlayerTransitionRetention / dispose 会改原字典。
        let retentionSnapshot = transitionRetentionStartedAt
        for (playerID, startedAt) in retentionSnapshot {
            guard now.timeIntervalSince(startedAt) > transitionRetentionMaxAge else { continue }
            guard let player = transitionRetainedPlayers[playerID],
                  ObjectIdentifier(player) == playerID else {
                transitionRetentionStartedAt.removeValue(forKey: playerID)
                continue
            }
            NSLog("[VideoWallpaperManager] 泄漏审计: 转场保留超龄 %.0fs 强制解除 %@ owners=%@",
                  now.timeIntervalSince(startedAt), String(describing: playerID),
                  transitionRetainedPlayerOwners[playerID]?.sorted().joined(separator: ",") ?? "")
            for screenID in transitionRetainedPlayerOwners[playerID] ?? [] {
                endPlayerTransitionRetention(player, for: screenID)
            }
            transitionRetentionStartedAt.removeValue(forKey: playerID)
            releasePlayerIfUnreferenced(player, looper: playerLeakAuditEntries[playerID]?.looper)
        }

        // 2. 滞留管线：不在任何活跃集合且超过宽限期 → 清 items 释放解码缓冲与文件句柄，
        //    再延迟摘层（摘层可能成为最后一个强引用触发 dealloc，避开 SIGSEGV 窗口）。
        let live = liveLeakAuditPlayerIDs()
        var staleEntries: [(ObjectIdentifier, LeakAuditEntry)] = []
        // 快照遍历：循环内会回收已释放条目（修改原字典）。
        for (playerID, entry) in playerLeakAuditEntries {
            if entry.player == nil {
                playerLeakAuditEntries.removeValue(forKey: playerID)  // 已正常释放，回收登记
                continue
            }
            if live.contains(playerID) || entry.hammerAttempted { continue }
            if now.timeIntervalSince(entry.createdAt) > playerLeakStaleGrace {
                staleEntries.append((playerID, entry))
            }
        }
        guard !staleEntries.isEmpty else { return }
        for (playerID, entry) in staleEntries {
            guard let player = entry.player else { continue }
            leakedPipelineCount += 1
            NSLog("[VideoWallpaperManager] 泄漏审计: 滞留管线强制清空 %@ path=%@ looper=%@ 累计滞留=\(leakedPipelineCount)",
                  String(describing: playerID),
                  anchoredVideoPathByPlayerID[playerID] ?? "?",
                  entry.looper != nil ? "yes" : "no")
            playerLeakAuditEntries[playerID]?.hammerAttempted = true
            player.pause()
            player.rate = 0
            player.removeAllItems()
            player.replaceCurrentItem(with: nil)
            entry.looper?.disableLooping()
            playerLeakAuditEntries[playerID]?.looper = nil
            sharedFollowerAttachmentTasks.removeValue(forKey: playerID)?.cancel()
            anchoredVideoPathByPlayerID.removeValue(forKey: playerID)
            sourceVideoItemByPlayerID.removeValue(forKey: playerID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak player] in
                guard let self, let player else { return }
                self.detachPlayerFromAllLayers(player)
                self.playerLeakAuditEntries.removeValue(forKey: ObjectIdentifier(player))
                self.stopPlayerLeakAuditTimerIfIdle()
            }
        }
    }

    private func retainWindowsTemporarily(_ retainedWindows: [WallpaperVideoWindow]) {
        guard !retainedWindows.isEmpty else { return }

        pendingWindowCleanups.retain(retainedWindows, for: delayedCleanupRetention)
    }

    /// 拆除单个屏幕的视频窗口、player 和 looper
    private func teardownWindow(for screenID: String) {
        AppLogger.error(.wallpaper, "Video teardown single window", metadata: [
            "screenID": screenID,
            "hasWindow": windows[screenID] != nil,
            "hasPlayer": players[screenID] != nil,
            "hasLooper": loopers[screenID] != nil,
            "hasItemObserver": playerItemObservers[screenID] != nil,
            "hasPlaybackEndObserver": playbackEndObservers[screenID] != nil
        ])

        // 拆窗前采样：保留每个源文件最后的有效位置供下次启动恢复。
        capturePlaybackPositions()
        if let player = players[screenID] {
            cancelSavedPlaybackPositionRestore(for: player)
        }
        playerItemObservers[screenID]?.invalidate()
        playerItemObservers.removeValue(forKey: screenID)
        playerItemObserverTokens.removeValue(forKey: screenID)
        fadeInTimeouts[screenID]?.cancel()
        fadeInTimeouts.removeValue(forKey: screenID)
        screenTransitionSourceRollbacks.removeValue(forKey: screenID)
        pendingCrossTypeVideoScreenIDs.remove(screenID)
        presentedVideoScreenIDs.remove(screenID)

        let playerBeforeRemoval = players[screenID]
        if let playerBeforeRemoval {
            pendingSharedFollowerScreenIDsByPlayerID[ObjectIdentifier(playerBeforeRemoval)]?.remove(screenID)
        }
        let ownedPlaybackEndObserver = playbackEndObservers[screenID]
        if let observer = ownedPlaybackEndObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackEndObservers.removeValue(forKey: screenID)
        }
        onEndModeScreens.remove(screenID)

        // 不要在共享引用还在时 disableLooping；把 looper 交给 releasePlayerIfUnreferenced 决策。
        let looper = loopers[screenID]
        loopers.removeValue(forKey: screenID)

        if let window = windows[screenID] {
            if let contentView = window.contentView as? WallpaperVideoContainerView {
                contentView.cancelPlayerTransitionIfNeeded()
                contentView.attachPlayer(nil)
            }
            window.contentView = nil
            window.orderOut(nil)
            windows.removeValue(forKey: screenID)
            windowFingerprintByScreenID.removeValue(forKey: screenID)
            retainWindowsTemporarily([window])
        }
        if let player = playerBeforeRemoval {
            // 先从 map 摘掉本屏引用，再判断其它屏是否仍共享该 player。
            players.removeValue(forKey: screenID)
            // 若本屏持有「播完即换」observer 且 player 仍被共享，迁到剩余任一 on-end 屏。
            if ownedPlaybackEndObserver != nil {
                rehomePlaybackEndObserverIfNeeded(for: player, preferredScreenID: nil)
            }
            releasePlayerIfUnreferenced(player, looper: looper)
        } else {
            looper?.disableLooping()
        }
        videoSizes.removeValue(forKey: screenID)
        videoLetterboxContentCrops.removeValue(forKey: screenID)
        videoLetterboxAnalysisTasks[screenID]?.cancel()
        videoLetterboxAnalysisTasks.removeValue(forKey: screenID)
        resetFrameInterpolationState(for: screenID)
        pendingDisplaySwitches.removeValue(forKey: screenID)
        if activeDisplaySwitchScreenID == screenID {
            releaseDisplaySwitchGate(screenID: screenID, reason: "teardownWindow")
        }
    }

    // MARK: - 锁屏壁纸管理

    private func discardOriginalWallpaperSnapshot() {
        defaults.removeObject(forKey: originalWallpaperKey)
    }

    /// 将预览图设为桌面壁纸，同时显式写入锁屏壁纸。
    /// 使用持久化存储，避免被系统清理。
    /// - Note: 如需同步等待完成，请直接调用 `applyPosterAsDesktopWallpaper`；此方法内部 fire-and-forget。
    private func setPosterAsDesktopWallpaper(_ posterURL: URL, targetScreen: NSScreen? = nil) {
        let targetScreens = targetScreen.map { [$0] } ?? NSScreen.screens
        for screen in targetScreens {
            let screenID = screen.wallpaperScreenIdentifier
            let generation = WallpaperCrossTypeTransitionCoordinator.shared.generation(for: screenID)
            posterTasks[screenID]?.cancel()
            posterTasks[screenID] = Task { @MainActor [weak self] in
                await self?.applyPosterAsDesktopWallpaper(
                    posterURL,
                    targetScreen: screen,
                    generation: generation
                )
                guard !Task.isCancelled else { return }
                self?.posterTasks.removeValue(forKey: screenID)
            }
        }
    }

    /// Publish the upcoming poster before an animated video transition reaches its
    /// deferred desktop write. Registers the poster so Space-switch resync and
    /// bookkeeping already reference the new image while the first frame settles.
    private func registerPendingPosterBackplate(
        _ posterURL: URL,
        targetScreen: NSScreen?
    ) {
        AppLogger.debug(.wallpaper, "posterSync: 注册 backplate（延迟 \(Int(deferredPosterSyncDelay * 1000))ms 后落桌面）", metadata: [
            "poster": posterURL.lastPathComponent,
            "screen": targetScreen?.localizedName ?? "all"
        ])
        guard isSystemWallpaperSyncEnabled, !shouldSkipStaticPosterForDynamicLockScreen else {
            return
        }

        let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
            .allowClipping: true
        ]
        let screens = targetScreen.map { [$0] } ?? NSScreen.screens
        for screen in screens {
            DesktopWallpaperSyncManager.shared.registerWallpaperSet(
                posterURL,
                for: screen,
                options: fillOptions, videoPoster: posterURL
            )
        }
    }

    private func schedulePosterAsDesktopWallpaperAfterPlaybackSettles(
        _ posterURL: URL,
        targetScreen: NSScreen?,
        expectedVideoURL: URL
    ) {
        let expectedURL = expectedVideoURL.standardizedFileURL
        let delayNanoseconds = UInt64(deferredPosterSyncDelay * 1_000_000_000)
        let targets: [(screenID: String, fingerprint: String)] = (targetScreen.map { [$0] } ?? NSScreen.screens)
            .map { ($0.wallpaperScreenIdentifier, $0.wallpaperScreenFingerprint) }

        // 与 applyPosterAsDesktopWallpaper 内的闸门一致：不会写桌面就不进采样保持，窗口保持不透明。
        let willWriteDesktop = isSystemWallpaperSyncEnabled && !shouldSkipStaticPosterForDynamicLockScreen

        for target in targets {
            let generation = WallpaperCrossTypeTransitionCoordinator.shared.generation(for: target.screenID)
            posterTasks[target.screenID]?.cancel()
            let holdToken: UUID? = willWriteDesktop ? beginVideoSamplingHold(screenID: target.screenID) : nil
            posterTasks[target.screenID] = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNanoseconds)
                guard let self else { return }
                var writtenURL: URL?
                var resolvedScreen: NSScreen?
                if !Task.isCancelled,
                   let currentScreen = NSScreen.screens.first(where: { screen in
                       screen.wallpaperScreenIdentifier == target.screenID &&
                       screen.wallpaperScreenFingerprint == target.fingerprint
                   }),
                   self.videoURL(for: currentScreen)?.standardizedFileURL == expectedURL {
                    resolvedScreen = currentScreen
                    writtenURL = await self.applyPosterAsDesktopWallpaper(
                        posterURL,
                        targetScreen: currentScreen,
                        expectedVideoURL: expectedURL,
                        generation: generation
                    )
                }
                guard !Task.isCancelled else { return }
                self.posterTasks.removeValue(forKey: target.screenID)
                guard let holdToken else { return }
                await self.finishVideoSamplingHold(
                    token: holdToken,
                    screen: resolvedScreen,
                    desktopURL: writtenURL,
                    video: expectedURL.lastPathComponent
                )
            }
        }
    }

    /// 同窗交叉淡入的前提：每块目标屏都已有可见的原生视频窗 + 播放器，且没有 Scene/Web/静态图
    /// 盖在上面。全局切换还要满足 rebuildWindows 里 stageGlobalSharedVideoTransition 的条件
    /// （共享解码或单屏），否则会退回 teardown + 新建窗，新窗不透明盖住桌面，菜单栏采不到。
    private func canCrossfadeVideoInPlace(targetScreen: NSScreen?, sharedDecoder: Bool) -> Bool {
        guard !useExternalVideoRenderer else { return false }
        let screens: [NSScreen]
        if let targetScreen {
            screens = [targetScreen]
        } else {
            guard sharedDecoder || NSScreen.screens.count == 1 else { return false }
            screens = NSScreen.screens
        }
        guard !screens.isEmpty else { return false }
        return screens.allSatisfy { screen in
            guard let entry = existingVideoWindowEntry(for: screen),
                  entry.window.contentView is WallpaperVideoContainerView,
                  entry.window.isVisible,
                  entry.window.alphaValue > 0.5,
                  players[entry.screenID] != nil,
                  presentedVideoScreenIDs.contains(entry.screenID) else { return false }
            if WallpaperEngineXBridge.shared.hasLivePresentation(on: screen) { return false }
            if StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen]) { return false }
            return true
        }
    }

    /// 扩展新底图已回执：与系统桌面写入复用同一段有限采样保持。
    /// 这里只处理原生视频；Web 沿用自身收尾，Scene 保留延迟显示。
    func holdDesktopSamplingAfterExtensionPush(displayIDs: [UInt32]) {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
        guard isSystemWallpaperSyncEnabled, !isScreenLocked else { return }
        let displays = Set(displayIDs)
        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  displays.contains(number.uint32Value), let window = windows[screenID],
                  let expectedURL = videoURL(for: screen)?.standardizedFileURL,
                  let owner = videoSamplingOwnershipByScreen[screenID],
                  WallpaperCrossTypeTransitionCoordinator.shared.isCurrent(owner, screenID: screenID) else { continue }
            lateSamplingPosterTasks.removeValue(forKey: screenID)?.cancel()
            let token = beginVideoSamplingHold(screenID: screenID)
            lateSamplingPosterTokens[screenID] = token
            // A newer request can fail before replacing this window. Restore the
            // same surviving window even then, never a replacement window/source.
            let isSameWindow: @MainActor () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return self.existingVideoWindowEntry(for: screen)?.window === window
                    && self.videoURL(for: screen)?.standardizedFileURL == expectedURL
            }
            lateSamplingPosterTasks[screenID] = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.finishVideoSamplingHold(
                    token: token, screen: screen, desktopURL: nil,
                    video: expectedURL.lastPathComponent, extensionSourceReady: true,
                    isCurrent: isSameWindow
                )
                guard self.lateSamplingPosterTokens[screenID] == token else { return }
                self.lateSamplingPosterTokens.removeValue(forKey: screenID)
                self.lateSamplingPosterTasks.removeValue(forKey: screenID)
            }
        }
    }

    /// 进入采样保持：复用窗改成非不透明 + 0.99999（视觉无差别），桌面层不被挂起。
    /// 若窗口仍在跨类型预热隐藏态（alpha=0），仅切非不透明，留给 reveal 按 isOpaque=false 淡入到 0.99999。
    @discardableResult
    private func beginVideoSamplingHold(screenID: String) -> UUID {
        let token = UUID()
        videoSamplingHoldTokens[screenID] = token
        if let window = windows[screenID] {
            window.isOpaque = false
            if !pendingCrossTypeVideoScreenIDs.contains(screenID), window.alphaValue >= 0.01 {
                window.alphaValue = Self.videoSamplingWindowAlpha
            }
        }
        return token
    }

    /// 结束采样保持：转回不透明。只动「仍处于非不透明」的窗口，硬切新建窗（本就不透明、
    /// 可能正在 0→1 淡入）不受影响。
    private func endVideoSamplingHold(screenID: String) {
        guard let window = windows[screenID], !window.isOpaque else { return }
        window.alphaValue = 1.0
        window.isOpaque = true
    }

    /// 读回确认 poster 已成系统桌面 → 再保持 15s → 转不透明。令牌过时（新 apply / 新保持）即放弃。
    /// 没写系统桌面但扩展底图已回执时同样保持采样；两条链均无新图才立即转不透明。
    private func finishVideoSamplingHold(
        token: UUID,
        screen: NSScreen?,
        desktopURL: URL?,
        video: String,
        extensionSourceReady: Bool = false,
        isCurrent: @MainActor () -> Bool = { true }
    ) async {
        // 屏幕重编号会把令牌迁到新 screenID，按令牌值找当前键。
        func currentScreenID() -> String? {
            guard isCurrent() else { return nil }
            return videoSamplingHoldTokens.first(where: { $0.value == token })?.key
        }
        guard currentScreenID() != nil else { return }

        var readbackOK = false
        var holdMS = 0
        if let desktopURL, let screen {
            readbackOK = await DesktopWallpaperSyncManager.shared.confirmed(desktopURL, on: [screen])
            guard currentScreenID() != nil else { return }
        }
        if readbackOK || extensionSourceReady {
            do { try await Task.sleep(nanoseconds: videoSamplingHoldAfterDesktopWrite) }
            catch { return }
            holdMS = Int(videoSamplingHoldAfterDesktopWrite / 1_000_000)
        }
        guard let screenID = currentScreenID() else { return }
        endVideoSamplingHold(screenID: screenID)
        AppLogger.error(.wallpaper, "[VideoTransition] 交叉淡入采样保持结束，转不透明", metadata: [
            "video": video,
            "hadPoster": desktopURL != nil ? "1" : "0",
            "readback": readbackOK ? "1" : "0",
            "holdMS": String(holdMS),
            "screen": screenID
        ])
    }

    private func cacheDisplaySwitchIfNeeded(
        videoURL: URL,
        posterURL: URL?,
        muted: Bool,
        targetScreen: NSScreen
    ) -> Bool {
        let screenID = targetScreen.wallpaperScreenIdentifier
        let pending = PendingDisplayVideoSwitch(
            videoURL: videoURL,
            posterURL: posterURL,
            muted: muted,
            screenID: screenID,
            fingerprint: targetScreen.wallpaperScreenFingerprint,
            screenName: targetScreen.localizedName,
            requestedAt: Date()
        )

        if let activeDisplaySwitchScreenID {
            // 同屏连续切换（自动下一张 / 菜单栏手动）：直接覆盖门控并立即应用最新请求，
            // 否则会把请求塞进 pending，界面看起来像“点了没反应”。
            if activeDisplaySwitchScreenID == screenID {
                pendingDisplaySwitches.removeValue(forKey: screenID)
                scheduleDisplaySwitchRelease(screenID: screenID, delay: displaySwitchTimeout, reason: "sameScreenSupersede")
                AppLogger.debug(.wallpaper, "Video switch supersedes active gate on same display", metadata: [
                    "screenID": screenID,
                    "screen": targetScreen.localizedName,
                    "video": videoURL.lastPathComponent
                ])
                return false
            }

            pendingDisplaySwitches[screenID] = pending
            AppLogger.debug(.wallpaper, "Video switch cached while another display is stabilizing", metadata: [
                "activeScreenID": activeDisplaySwitchScreenID,
                "queuedScreenID": screenID,
                "queuedScreen": targetScreen.localizedName,
                "video": videoURL.lastPathComponent,
                "queueSize": pendingDisplaySwitches.count
            ])
            return true
        }

        activeDisplaySwitchScreenID = screenID
        scheduleDisplaySwitchRelease(screenID: screenID, delay: displaySwitchTimeout, reason: "timeout")
        AppLogger.debug(.wallpaper, "Video switch gate acquired", metadata: [
            "screenID": screenID,
            "screen": targetScreen.localizedName,
            "video": videoURL.lastPathComponent
        ])
        return false
    }

    private func scheduleDisplaySwitchStableRelease(screenID: String, reason: String) {
        guard activeDisplaySwitchScreenID == screenID else { return }
        scheduleDisplaySwitchRelease(screenID: screenID, delay: displaySwitchStableDelay, reason: reason)
    }

    private func scheduleDisplaySwitchRelease(screenID: String, delay: TimeInterval, reason: String) {
        displaySwitchReleaseWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.releaseDisplaySwitchGate(screenID: screenID, reason: reason)
        }
        displaySwitchReleaseWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func releaseDisplaySwitchGate(screenID: String, reason: String) {
        guard activeDisplaySwitchScreenID == screenID else { return }
        displaySwitchReleaseWorkItem?.cancel()
        displaySwitchReleaseWorkItem = nil
        activeDisplaySwitchScreenID = nil

        AppLogger.debug(.wallpaper, "Video switch gate released", metadata: [
            "screenID": screenID,
            "reason": reason,
            "queueSize": pendingDisplaySwitches.count
        ])

        applyNextCachedDisplaySwitchIfPossible()
    }

    private func applyNextCachedDisplaySwitchIfPossible() {
        guard activeDisplaySwitchScreenID == nil else { return }
        guard let next = pendingDisplaySwitches.values.sorted(by: { $0.requestedAt < $1.requestedAt }).first else {
            return
        }

        pendingDisplaySwitches.removeValue(forKey: next.screenID)
        guard let screen = NSScreen.screens.first(where: { screen in
            screen.wallpaperScreenIdentifier == next.screenID ||
            screen.wallpaperScreenFingerprint == next.fingerprint
        }) else {
            AppLogger.error(.wallpaper, "Dropped cached video switch because display is gone", metadata: [
                "screenID": next.screenID,
                "fingerprint": next.fingerprint,
                "screen": next.screenName,
                "video": next.videoURL.lastPathComponent
            ])
            applyNextCachedDisplaySwitchIfPossible()
            return
        }

        AppLogger.debug(.wallpaper, "Applying cached video switch", metadata: [
            "screenID": screen.wallpaperScreenIdentifier,
            "screen": screen.localizedName,
            "video": next.videoURL.lastPathComponent,
            "remainingQueue": pendingDisplaySwitches.count
        ])

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.applyVideoWallpaper(
                    from: next.videoURL,
                    posterURL: next.posterURL,
                    muted: next.muted,
                    targetScreen: screen,
                    animatedTransition: true
                )
            } catch {
                AppLogger.error(.wallpaper, "Cached video switch failed", metadata: [
                    "screenID": screen.wallpaperScreenIdentifier,
                    "screen": screen.localizedName,
                    "video": next.videoURL.lastPathComponent,
                    "error": error.localizedDescription
                ])
                if self.activeDisplaySwitchScreenID == screen.wallpaperScreenIdentifier {
                    self.releaseDisplaySwitchGate(
                        screenID: screen.wallpaperScreenIdentifier,
                        reason: "cachedSwitchFailed"
                    )
                } else if self.activeDisplaySwitchScreenID == nil {
                    self.applyNextCachedDisplaySwitchIfPossible()
                }
            }
        }
    }

    /// 返回真正写进系统桌面的槽位文件（读回比对用），未写返回 nil。
    @discardableResult
    private func applyPosterAsDesktopWallpaperSync(_ posterURL: URL, targetScreen: NSScreen? = nil) -> URL? {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return nil }
        AppLogger.debug(.wallpaper, "posterSync: 同步设置桌面壁纸", metadata: [
            "poster": posterURL.lastPathComponent,
            "screen": targetScreen?.localizedName ?? "all"
        ])
        // 安全兜底：动态锁屏启用时绝不设置静态桌面壁纸。
        if shouldSkipStaticPosterForDynamicLockScreen {
            print("[VideoWallpaperManager] 🔒 [sync poster safety] 动态锁屏已启用，跳过静态桌面 poster 设置")
            return nil
        }

        // 系统壁纸同步关闭时，冻结 setDesktopImageURL 链路（mp4/场景/web 动态壁纸不受影响）
        if !isSystemWallpaperSyncEnabled {
            print("[VideoWallpaperManager] 🧊 [sync poster safety] 系统壁纸同步已关闭，跳过静态桌面 poster 设置")
            return nil
        }

        let workspace = NSWorkspace.shared
        do {
            let data = try Data(contentsOf: posterURL)
            let persistentURL = try saveDesktopPoster(data, from: posterURL)
            print("[VideoWallpaperManager] [sync] Saved poster to persistent location: \(persistentURL.path)")

            let screensToSet: [NSScreen]
            if let targetScreen = targetScreen {
                screensToSet = [targetScreen]
            } else {
                screensToSet = NSScreen.screens
            }

            let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
                .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
                .allowClipping: true
            ]
            for screen in screensToSet {
                try workspace.setDesktopImageURLForAllSpaces(persistentURL, for: screen, options: fillOptions)
                DesktopWallpaperSyncManager.shared.registerWallpaperSet(
                    persistentURL,
                    for: screen,
                    options: fillOptions, videoPoster: posterURL
                )
            }
            print("[VideoWallpaperManager] [sync] Set poster as desktop wallpaper for \(screensToSet.count) screen(s)")
            return persistentURL
        } catch {
            print("[VideoWallpaperManager] [sync] Failed to set poster: \(error)")
            return nil
        }
    }

    /// 异步可等待的 poster 设置核心逻辑。返回真正写进系统桌面的槽位文件（读回比对用），未写返回 nil。
    @discardableResult
    private func applyPosterAsDesktopWallpaper(
        _ posterURL: URL,
        targetScreen: NSScreen,
        expectedVideoURL: URL? = nil,
        generation: UInt64
    ) async -> URL? {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return nil }
        // 检查是否已被取消（快速连续切换壁纸时，旧任务应放弃）
        try? await Task.sleep(nanoseconds: 0)
        guard !Task.isCancelled else { return nil }

        // 安全兜底：动态锁屏启用时绝不设置静态桌面壁纸，避免覆盖用户手动选择的锁屏实例。
        if shouldSkipStaticPosterForDynamicLockScreen {
            print("[VideoWallpaperManager] 🔒 [poster safety] 动态锁屏已启用，跳过静态桌面 poster 设置")
            return nil
        }

        // 系统壁纸同步关闭时，冻结 setDesktopImageURL 链路（mp4/场景/web 动态壁纸不受影响）
        if !isSystemWallpaperSyncEnabled {
            print("[VideoWallpaperManager] 🧊 [poster safety] 系统壁纸同步已关闭，跳过静态桌面 poster 设置")
            return nil
        }

        let workspace = NSWorkspace.shared
        do {
            // 1. 读取预览图（本地文件或网络）
            let data: Data
            if posterURL.isFileURL {
                data = try Data(contentsOf: posterURL)
            } else {
                let (d, _) = try await URLSession.shared.data(from: posterURL)
                data = d
            }
            guard !Task.isCancelled, !isTerminating, isSystemWallpaperSyncEnabled,
                  !shouldSkipStaticPosterForDynamicLockScreen,
                  expectedVideoURL == nil || assignedVideoURL(for: targetScreen)?.standardizedFileURL == expectedVideoURL?.standardizedFileURL,
                  self.posterURL(for: targetScreen).map({ $0 == posterURL }) ?? true,
                  WallpaperCrossTypeTransitionCoordinator.shared.generation(for: targetScreen.wallpaperScreenIdentifier) == generation,
                  NSScreen.screens.contains(where: { $0.wallpaperScreenIdentifier == targetScreen.wallpaperScreenIdentifier
                      && $0.wallpaperScreenFingerprint == targetScreen.wallpaperScreenFingerprint }) else { return nil }

            let persistentURL = try saveDesktopPoster(data, from: posterURL)
            print("[VideoWallpaperManager] Saved poster to persistent location: \(persistentURL.path)")

            // 使用 "充满屏幕" 缩放模式，避免锁屏出现填充色（与手动设置行为一致）
            let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
                .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
                .allowClipping: true
            ]
            try workspace.setDesktopImageURLForAllSpaces(persistentURL, for: targetScreen, options: fillOptions)
            DesktopWallpaperSyncManager.shared.registerWallpaperSet(
                persistentURL, for: targetScreen, options: fillOptions, videoPoster: posterURL
            )
            // macOS 锁屏壁纸默认跟随桌面壁纸，无需额外设置
            return persistentURL
        } catch {
            print("[VideoWallpaperManager] Failed to set poster: \(error)")
            return nil
        }
    }

    private func saveDesktopPoster(_ data: Data, from source: URL) throws -> URL {
        let key = SceneOfflineBakeService.stableOrphanCacheItemID(contentRootPath: source.absoluteString)
        let slot = 1 - posterSlots[key, default: 0]
        posterSlots[key] = slot
        let url = persistedPosterDirectory.appendingPathComponent("poster_\(slot)_\(key)")
            .appendingPathExtension(source.pathExtension.isEmpty ? "jpg" : source.pathExtension)
        try data.write(to: url, options: .atomic)
        cleanupOldPosters(keeping: url)
        return url
    }

    /// 保留最近的副本和所有仍在使用的屏幕底图。
    private func cleanupOldPosters(keeping keepURL: URL) {
        do {
            let files = try FileManager.default.contentsOfDirectory(
                at: persistedPosterDirectory,
                includingPropertiesForKeys: [.creationDateKey],
                options: .skipsHiddenFiles
            )

            // 按创建时间排序，保留最新的5个
            let sortedFiles = files
                .filter { $0.lastPathComponent.hasPrefix("poster_") }
                .compactMap { url -> (URL, Date)? in
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                          let date = attrs[.creationDate] as? Date else { return nil }
                    return (url, date)
                }
                .sorted { $0.1 > $1.1 }

            // 删除旧的（保留5个 + 当前要保存的）
            let filesToDelete = sortedFiles.dropFirst(5)
            for (url, _) in filesToDelete {
                if url != keepURL, !DesktopWallpaperSyncManager.shared.isRegisteredDesktopCopy(url) {
                    try? FileManager.default.removeItem(at: url)
                    print("[VideoWallpaperManager] Cleaned up old poster: \(url.lastPathComponent)")
                }
            }
        } catch {
            print("[VideoWallpaperManager] Failed to cleanup old posters: \(error)")
        }
    }

    /// 清理所有持久化的预览图文件
    private func cleanupPersistedPosters() {
        do {
            let files = try FileManager.default.contentsOfDirectory(
                at: persistedPosterDirectory,
                includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles
            )
            for file in files where file.lastPathComponent.hasPrefix("poster_") {
                try? FileManager.default.removeItem(at: file)
                print("[VideoWallpaperManager] Cleaned up persisted poster: \(file.lastPathComponent)")
            }
        } catch {
            print("[VideoWallpaperManager] Failed to cleanup persisted posters: \(error)")
        }
    }

    /// Mixed-source restore still applies per display, but later screens must
    /// not treat earlier live windows as missing. Same-source restore already
    /// uses a single `targetScreen: nil` apply above.
    private func restoreExternalVideoWallpapersByScreen(
        _ targetScreens: [NSScreen],
        fallbackURL: URL,
        muted: Bool
    ) async throws {
        for screen in targetScreens {
            try await applyVideoWallpaperViaExternalRenderer(
                from: videoURL(for: screen) ?? fallbackURL,
                posterURL: posterURL(for: screen),
                muted: muted,
                targetScreen: screen,
                usesSharedVideoDecoder: false,
                animatedTransition: false,
                forceRebuild: false
            )
        }
    }

    func restoreIfNeeded() async {
        guard BackgroundRuntimeRole.isHelper else { return }
        ensureResumePositionsLoaded()

        guard
            let data = defaults.data(forKey: stateKey),
            let savedState = try? JSONDecoder().decode(SavedVideoWallpaperState.self, from: data),
            let url = URL(string: savedState.fileURL),
            FileManager.default.fileExists(atPath: url.path)
        else {
            defaults.removeObject(forKey: stateKey)
            return
        }

        // 恢复预览图 URL（兼容旧版单例 poster）
        let globalPosterURL = savedState.posterURL.flatMap { URL(string: $0) }
        // 恢复 per-screen poster（新版）
        let restoredPosterURLs = savedState.posterURLs?.compactMapValues { URL(string: $0) } ?? [:]
        let restoredPosterURLsByFingerprint = savedState.posterURLsByFingerprint?.compactMapValues { URL(string: $0) } ?? [:]
        let restoredVideoURLs = savedState.videoURLs?.compactMapValues { URL(string: $0) } ?? [:]
        let restoredVideoURLsByFingerprint = savedState.videoURLsByFingerprint?.compactMapValues { URL(string: $0) } ?? [:]
        posterURLByScreen = restoredPosterURLs
        posterURLByScreenFingerprint = restoredPosterURLsByFingerprint
        videoURLByScreen = restoredVideoURLs
        videoURLByScreenFingerprint = restoredVideoURLsByFingerprint
        usesSharedVideoDecoder = savedState.usesSharedVideoDecoder ?? false
        // 兼容旧数据：如果 per-screen 为空但有全局 poster，平铺到所有目标屏
        if posterURLByScreen.isEmpty, let globalPosterURL, let ids = savedState.videoScreenIDs {
            for screenID in ids {
                posterURLByScreen[screenID] = globalPosterURL
            }
        }
        if posterURLByScreenFingerprint.isEmpty, let globalPosterURL, let fingerprints = savedState.videoScreenFingerprints {
            for fingerprint in fingerprints {
                posterURLByScreenFingerprint[fingerprint] = globalPosterURL
            }
        }
        if videoURLByScreen.isEmpty, let ids = savedState.videoScreenIDs {
            for screenID in ids {
                videoURLByScreen[screenID] = url
            }
        }
        if videoURLByScreenFingerprint.isEmpty, let fingerprints = savedState.videoScreenFingerprints {
            for fingerprint in fingerprints {
                videoURLByScreenFingerprint[fingerprint] = url
            }
        }
        videoTargetScreenIDs = Set(savedState.videoScreenIDs ?? [])
        videoTargetScreenFingerprints = Set(savedState.videoScreenFingerprints ?? [])

        do {
            AppLogger.error(.wallpaper, "Video restore begin", metadata: [
                "explicitTargets": savedState.hasExplicitScreenTargets,
                "screenIDs": (savedState.videoScreenIDs ?? []).joined(separator: ","),
                "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
            ])

            // P1: 子进程渲染路径——启动恢复也走子进程
            if useExternalVideoRenderer {
                AppLogger.info(.wallpaper, "Video restore 走子进程渲染路径")
                isMuted = savedState.isMuted
                volume = savedState.volume ?? (savedState.isMuted ? 0 : 1)
                volumeByScreen = savedState.volumeByScreen ?? [:]
                volumeByScreenFingerprint = savedState.volumeByScreenFingerprint ?? [:]
                currentPosterURL = globalPosterURL
                externalRenderingActive = true
                resetExternalWakeRecoveryTracking(suspended: isScreenLocked)
                isPaused = savedState.isPaused
                userRequestedPause = savedState.isPaused
                let savedScreenIDs = Set(savedState.videoScreenIDs ?? [])
                let savedFingerprints = Set(savedState.videoScreenFingerprints ?? [])
                let targetScreens = savedState.hasExplicitScreenTargets
                    ? NSScreen.screens.filter { screen in
                        savedScreenIDs.contains(screen.wallpaperScreenIdentifier)
                            || WallpaperScreenIdentity.containsFingerprint(
                                savedFingerprints,
                                matching: screen.wallpaperScreenFingerprint
                            )
                    }
                    : NSScreen.screens
                if !targetScreens.isEmpty {
                    let uniqueSourceURLs = Set(
                        targetScreens.map {
                            (videoURL(for: $0) ?? url).standardizedFileURL
                        }
                    )
                    if uniqueSourceURLs.count == 1 {
                        try await applyVideoWallpaperViaExternalRenderer(
                            from: uniqueSourceURLs.first ?? url,
                            posterURL: globalPosterURL ?? posterURL(for: targetScreens[0]),
                            muted: savedState.isMuted,
                            targetScreen: nil,
                            usesSharedVideoDecoder: self.usesSharedVideoDecoder
                                || targetScreens.count > 1,
                            animatedTransition: false,
                            forceRebuild: false
                        )
                    } else {
                        try await restoreExternalVideoWallpapersByScreen(
                            targetScreens,
                            fallbackURL: url,
                            muted: savedState.isMuted
                        )
                    }
                }
                if targetScreens.isEmpty {
                    syncCurrentVideoURL()
                    AppLogger.info(.wallpaper, "视频恢复等待目标显示器重新出现")
                } else if savedState.isPaused {
                    pauseWallpaper()
                }
                return
            }

            if savedState.hasExplicitScreenTargets {
                discardOriginalWallpaperSnapshot()
                syncCurrentVideoURL()
                currentPosterURL = globalPosterURL  // 兼容旧代码
                isMuted = savedState.isMuted
                volume = savedState.volume ?? (savedState.isMuted ? 0 : 1)
                volumeByScreen = savedState.volumeByScreen ?? [:]
                volumeByScreenFingerprint = savedState.volumeByScreenFingerprint ?? [:]
                isPaused = false
                videoTargetScreenIDs = Set(savedState.videoScreenIDs ?? [])
                videoTargetScreenFingerprints = Set(savedState.videoScreenFingerprints ?? [])

                // 启动恢复时不要重写系统静态 poster。上次退出前的系统壁纸已经是兜底图，
                // 此处只登记状态；避免三屏同时启动播放器时再触发 WindowServer/桌面壁纸写入。
                for screen in screensForVideoWallpaperTargets() {
                    if let posterURL = posterURL(for: screen) {
                        DesktopWallpaperSyncManager.shared.registerWallpaperSet(posterURL, for: screen, videoPoster: posterURL)
                    }
                }
                try rebuildWindows()
                updateAudioSession()
                if savedState.isPaused {
                    pauseWallpaper()
                }
                persistState()

                // 恢复完成后,如果扩展已激活,需要同步视频源到扩展
                // 开机时扩展可能先于 App 视频源恢复而启动,此时 checkExtensionState() 因 hasActiveVideoWallpaper=false 未触发同步
                if #available(macOS 26.0, *), !BackgroundRuntimeRole.isIsolatedTest, isLockScreenEnabled {
                    if isLockScreenExtensionActive {
                        print("[VideoWallpaperManager] 📺 视频源恢复完成,扩展已激活,同步视频源到锁屏扩展")
                        syncAllDisplayVideosToExtension()
                    } else {
                        // 扩展未激活，可能是开机后系统未自动启动扩展
                        // 延迟 2 秒后发送系统桌面通知，尝试触发系统刷新壁纸设置从而启动扩展
                        print("[VideoWallpaperManager] ⏳ 扩展未激活，延迟触发系统壁纸刷新")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                            guard let self else { return }
                            print("[VideoWallpaperManager] 📢 发送 com.apple.desktop 通知，尝试触发扩展启动")
                            // 发送系统桌面壁纸刷新通知，可能触发系统重新启动扩展
                            DistributedNotificationCenter.default().postNotificationName(
                                NSNotification.Name("com.apple.desktop"),
                                object: nil,
                                userInfo: nil,
                                deliverImmediately: true
                            )
                            // 再延迟 3 秒后检查扩展是否被启动
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                                guard let self else { return }
                                self.checkExtensionState()
                                if self.isLockScreenExtensionActive {
                                    print("[VideoWallpaperManager] 📺 系统通知触发后扩展已激活，同步视频源")
                                    self.syncAllDisplayVideosToExtension()
                                } else {
                                    print("[VideoWallpaperManager] ⚠️ 系统通知未能触发扩展启动，等待用户手动打开设置")
                                }
                            }
                        }
                    }
                }
            } else {
                discardOriginalWallpaperSnapshot()
                currentVideoURL = url
                currentPosterURL = globalPosterURL
                isMuted = savedState.isMuted
                volume = savedState.volume ?? (savedState.isMuted ? 0 : 1)
                volumeByScreen = savedState.volumeByScreen ?? [:]
                volumeByScreenFingerprint = savedState.volumeByScreenFingerprint ?? [:]
                isPaused = false
                let screens = NSScreen.screens
                videoTargetScreenIDs = Set(screens.map(\.wallpaperScreenIdentifier))
                videoTargetScreenFingerprints = Set(screens.map(\.wallpaperScreenFingerprint))
                videoURLByScreen.removeAll()
                videoURLByScreenFingerprint.removeAll()
                posterURLByScreen.removeAll()
                posterURLByScreenFingerprint.removeAll()

                for screen in NSScreen.screens {
                    let screenID = screen.wallpaperScreenIdentifier
                    resetVideoLetterboxState(for: screenID)
                    resetFrameInterpolationState(for: screenID)
                    videoURLByScreen[screenID] = url
                    videoURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = url
                    posterURLByScreen[screenID] = globalPosterURL
                    posterURLByScreenFingerprint[screen.wallpaperScreenFingerprint] = globalPosterURL
                    if let globalPosterURL {
                        DesktopWallpaperSyncManager.shared.registerWallpaperSet(globalPosterURL, for: screen, videoPoster: globalPosterURL)
                    }
                }

                try rebuildWindows()
                updateAudioSession()
                syncCurrentVideoURL()
                persistState()

                for screen in screens {
                    let screenVolume = volume(for: screen)
                    let screenID = screen.wallpaperScreenIdentifier
                    players[screenID]?.volume = isMuted ? 0 : Float(screenVolume)
                }
                if savedState.isPaused {
                    pauseWallpaper()
                }

                if #available(macOS 26.0, *), isLockScreenEnabled {
                    LockScreenWallpaperService.shared.syncInstanceCatalogToSocketServer()
                    syncAllDisplayVideosToExtension()
                }
            }
            applySavedPlaybackPositions()
            AppLogger.error(.wallpaper, "Video restore completed", metadata: [
                "windows": String(windows.count),
                "players": String(players.count)
            ])
        } catch {
            AppLogger.error(.wallpaper, "Video restore failed", metadata: [
                "error": error.localizedDescription
            ])
            defaults.removeObject(forKey: stateKey)
        }
    }

    /// 批量更新持久化状态中的文件路径（目录迁移后调用）
    func bulkUpdatePaths(oldPrefix: String, newPrefix: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("video.paths", ["oldPrefix": oldPrefix, "newPrefix": newPrefix]); return }

        guard let data = defaults.data(forKey: stateKey),
              var savedState = try? JSONDecoder().decode(SavedVideoWallpaperState.self, from: data) else {
            return
        }
        var changed = false
        if savedState.fileURL.hasPrefix(oldPrefix) {
            savedState = SavedVideoWallpaperState(
                fileURL: newPrefix + String(savedState.fileURL.dropFirst(oldPrefix.count)),
                posterURL: savedState.posterURL.flatMap { url in
                    url.hasPrefix(oldPrefix) ? newPrefix + String(url.dropFirst(oldPrefix.count)) : url
                },
                isMuted: savedState.isMuted,
                isPaused: savedState.isPaused,
                volume: savedState.volume,
                volumeByScreen: savedState.volumeByScreen,
                volumeByScreenFingerprint: savedState.volumeByScreenFingerprint,
                usesSharedVideoDecoder: savedState.usesSharedVideoDecoder,
                videoScreenIDs: savedState.videoScreenIDs,
                videoScreenFingerprints: savedState.videoScreenFingerprints,
                videoURLs: savedState.videoURLs?.mapValues { url in
                    url.hasPrefix(oldPrefix) ? newPrefix + String(url.dropFirst(oldPrefix.count)) : url
                },
                videoURLsByFingerprint: savedState.videoURLsByFingerprint?.mapValues { url in
                    url.hasPrefix(oldPrefix) ? newPrefix + String(url.dropFirst(oldPrefix.count)) : url
                },
                posterURLs: savedState.posterURLs?.mapValues { url in
                    url.hasPrefix(oldPrefix) ? newPrefix + String(url.dropFirst(oldPrefix.count)) : url
                },
                posterURLsByFingerprint: savedState.posterURLsByFingerprint?.mapValues { url in
                    url.hasPrefix(oldPrefix) ? newPrefix + String(url.dropFirst(oldPrefix.count)) : url
                }
            )
            changed = true
        }
        if changed, let encoded = try? JSONEncoder().encode(savedState) {
            defaults.set(encoded, forKey: stateKey)
            print("[VideoWallpaperManager] Updated persisted paths from \(oldPrefix) to \(newPrefix)")
        }
    }

    private static func rewrittenFileURL(_ url: URL, from oldPath: String, to newPath: String) -> URL? {
        guard url.isFileURL,
              let updated = WorkshopPathIdentity.replacingPathPrefix(url.path, from: oldPath, to: newPath) else {
            return nil
        }
        return URL(fileURLWithPath: updated, isDirectory: url.hasDirectoryPath)
    }

    private static func rewrittenURLString(_ raw: String, from oldPath: String, to newPath: String) -> String? {
        if raw.hasPrefix("file://"), let url = URL(string: raw), url.isFileURL {
            guard let updated = WorkshopPathIdentity.replacingPathPrefix(url.path, from: oldPath, to: newPath) else {
                return nil
            }
            return URL(fileURLWithPath: updated, isDirectory: url.hasDirectoryPath).absoluteString
        }
        return WorkshopPathIdentity.replacingPathPrefix(raw, from: oldPath, to: newPath)
    }

    /// 单个库条目或其目录重命名后，同步更新持久化与内存中的视频/海报路径。
    /// 保持正在播放的 AVPlayer 不断流；若动态锁屏开启且活跃视频路径命中，则刷新扩展源 ID。
    @MainActor
    func updateItemPath(from oldPath: String, to newPath: String) {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return }

        var activeVideoPathMatched = false
        var memoryStateChanged = false

        // 1. 更新内存中的视频 / 海报 URL 映射
        if let current = currentVideoURL,
           let updated = Self.rewrittenFileURL(current, from: oldPath, to: newPath) {
            currentVideoURL = updated
            activeVideoPathMatched = true
            memoryStateChanged = true
        }
        if let poster = currentPosterURL,
           let updated = Self.rewrittenFileURL(poster, from: oldPath, to: newPath) {
            currentPosterURL = updated
            memoryStateChanged = true
        }

        for (screenID, url) in videoURLByScreen {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                videoURLByScreen[screenID] = updated
                activeVideoPathMatched = true
                memoryStateChanged = true
            }
        }
        for (fingerprint, url) in videoURLByScreenFingerprint {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                videoURLByScreenFingerprint[fingerprint] = updated
                activeVideoPathMatched = true
                memoryStateChanged = true
            }
        }
        for (screenID, url) in posterURLByScreen {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                posterURLByScreen[screenID] = updated
                memoryStateChanged = true
            }
        }
        for (fingerprint, url) in posterURLByScreenFingerprint {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                posterURLByScreenFingerprint[fingerprint] = updated
                memoryStateChanged = true
            }
        }
        for (playerID, anchoredPath) in anchoredVideoPathByPlayerID {
            if let updated = WorkshopPathIdentity.replacingPathPrefix(anchoredPath, from: oldPath, to: newPath) {
                anchoredVideoPathByPlayerID[playerID] = updated
                activeVideoPathMatched = true
            }
        }
        for (screenID, url) in frameInterpolatedPlaybackURLByScreen {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                frameInterpolatedPlaybackURLByScreen[screenID] = updated
            }
        }

        // 迁移内存海报图片缓存键
        let matchingPosterCacheKeys = posterImageCache.keys.compactMap { key -> (String, String)? in
            guard let updated = WorkshopPathIdentity.replacingPathPrefix(key, from: oldPath, to: newPath) else {
                return nil
            }
            return (key, updated)
        }
        for (oldKey, newKey) in matchingPosterCacheKeys {
            if let image = posterImageCache.removeValue(forKey: oldKey) {
                posterImageCache[newKey] = image
            }
        }

        // 迁移待处理切屏与转场回滚快照中的路径
        for (screenID, pending) in pendingDisplaySwitches {
            let nextVideo = Self.rewrittenFileURL(pending.videoURL, from: oldPath, to: newPath)
            let nextPoster = pending.posterURL.flatMap { Self.rewrittenFileURL($0, from: oldPath, to: newPath) }
            if nextVideo != nil || nextPoster != nil {
                pendingDisplaySwitches[screenID] = PendingDisplayVideoSwitch(
                    videoURL: nextVideo ?? pending.videoURL,
                    posterURL: nextPoster ?? pending.posterURL,
                    muted: pending.muted,
                    screenID: pending.screenID,
                    fingerprint: pending.fingerprint,
                    screenName: pending.screenName,
                    requestedAt: pending.requestedAt
                )
            }
        }
        for (screenID, rollback) in screenTransitionSourceRollbacks {
            let nextVideo = Self.rewrittenFileURL(rollback.videoURL, from: oldPath, to: newPath)
            let nextPoster = rollback.posterURL.flatMap { Self.rewrittenFileURL($0, from: oldPath, to: newPath) }
            if nextVideo != nil || nextPoster != nil {
                screenTransitionSourceRollbacks[screenID] = ScreenTransitionSourceRollback(
                    videoURL: nextVideo ?? rollback.videoURL,
                    posterURL: nextPoster ?? rollback.posterURL,
                    fingerprint: rollback.fingerprint
                )
            }
        }
        if let rollback = globalTransitionSourceRollback {
            let nextCurrent = rollback.currentVideoURL.flatMap { Self.rewrittenFileURL($0, from: oldPath, to: newPath) }
            let nextPoster = rollback.currentPosterURL.flatMap { Self.rewrittenFileURL($0, from: oldPath, to: newPath) }
            var changed = nextCurrent != nil || nextPoster != nil
            var nextByScreen = rollback.videoURLByScreen
            for (k, v) in nextByScreen {
                if let u = Self.rewrittenFileURL(v, from: oldPath, to: newPath) {
                    nextByScreen[k] = u
                    changed = true
                }
            }
            var nextByFP = rollback.videoURLByScreenFingerprint
            for (k, v) in nextByFP {
                if let u = Self.rewrittenFileURL(v, from: oldPath, to: newPath) {
                    nextByFP[k] = u
                    changed = true
                }
            }
            var nextPosterByScreen = rollback.posterURLByScreen
            for (k, v) in nextPosterByScreen {
                if let u = Self.rewrittenFileURL(v, from: oldPath, to: newPath) {
                    nextPosterByScreen[k] = u
                    changed = true
                }
            }
            var nextPosterByFP = rollback.posterURLByScreenFingerprint
            for (k, v) in nextPosterByFP {
                if let u = Self.rewrittenFileURL(v, from: oldPath, to: newPath) {
                    nextPosterByFP[k] = u
                    changed = true
                }
            }
            if changed {
                globalTransitionSourceRollback = GlobalTransitionSourceRollback(
                    currentVideoURL: nextCurrent ?? rollback.currentVideoURL,
                    currentPosterURL: nextPoster ?? rollback.currentPosterURL,
                    videoURLByScreen: nextByScreen,
                    videoURLByScreenFingerprint: nextByFP,
                    posterURLByScreen: nextPosterByScreen,
                    posterURLByScreenFingerprint: nextPosterByFP
                )
            }
        }

        // 2. 更新倍速记录与断点续播记录（内存 + 持久化）
        if !playbackRateByPath.isEmpty {
            var rateChanged = false
            var nextRates = playbackRateByPath
            for (path, rate) in playbackRateByPath {
                if let updated = WorkshopPathIdentity.replacingPathPrefix(path, from: oldPath, to: newPath) {
                    nextRates.removeValue(forKey: path)
                    nextRates[updated] = rate
                    rateChanged = true
                }
            }
            if rateChanged {
                playbackRateByPath = nextRates
                persistPlaybackRates()
            }
        } else if let data = defaults.data(forKey: playbackRateByPathKey),
                  var decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            var rateChanged = false
            for (path, rate) in Array(decoded) {
                if let updated = WorkshopPathIdentity.replacingPathPrefix(path, from: oldPath, to: newPath) {
                    decoded.removeValue(forKey: path)
                    decoded[updated] = rate
                    rateChanged = true
                }
            }
            if rateChanged, let encoded = try? JSONEncoder().encode(decoded) {
                defaults.set(encoded, forKey: playbackRateByPathKey)
            }
        }

        if resumePositionsLoaded {
            var resumeChanged = false
            var nextResume = resumePositions
            for (path, pos) in resumePositions {
                if let updated = WorkshopPathIdentity.replacingPathPrefix(path, from: oldPath, to: newPath) {
                    nextResume.removeValue(forKey: path)
                    nextResume[updated] = pos
                    resumeChanged = true
                }
            }
            if resumeChanged {
                resumePositions = nextResume
                defaults.set(resumePositions, forKey: resumePositionsKey)
            }
        } else if var persistedResume = defaults.dictionary(forKey: resumePositionsKey) as? [String: Double] {
            var resumeChanged = false
            for (path, pos) in Array(persistedResume) {
                if let updated = WorkshopPathIdentity.replacingPathPrefix(path, from: oldPath, to: newPath) {
                    persistedResume.removeValue(forKey: path)
                    persistedResume[updated] = pos
                    resumeChanged = true
                }
            }
            if resumeChanged {
                defaults.set(persistedResume, forKey: resumePositionsKey)
            }
        }

        // 3. 更新持久化的 SavedVideoWallpaperState（覆盖所有字段，包括断屏/离线记录）
        if let data = defaults.data(forKey: stateKey),
           let savedState = try? JSONDecoder().decode(SavedVideoWallpaperState.self, from: data) {
            var persistedChanged = false

            let nextFileURL: String
            if let updated = Self.rewrittenURLString(savedState.fileURL, from: oldPath, to: newPath) {
                nextFileURL = updated
                persistedChanged = true
            } else {
                nextFileURL = savedState.fileURL
            }

            let nextPosterURL: String? = savedState.posterURL.map { raw in
                if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                    persistedChanged = true
                    return updated
                }
                return raw
            }

            let nextVideoURLs: [String: String]? = savedState.videoURLs?.mapValues { raw in
                if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                    persistedChanged = true
                    return updated
                }
                return raw
            }

            let nextVideoURLsByFP: [String: String]? = savedState.videoURLsByFingerprint?.mapValues { raw in
                if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                    persistedChanged = true
                    return updated
                }
                return raw
            }

            let nextPosterURLs: [String: String]? = savedState.posterURLs?.mapValues { raw in
                if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                    persistedChanged = true
                    return updated
                }
                return raw
            }

            let nextPosterURLsByFP: [String: String]? = savedState.posterURLsByFingerprint?.mapValues { raw in
                if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                    persistedChanged = true
                    return updated
                }
                return raw
            }

            if persistedChanged {
                let updatedState = SavedVideoWallpaperState(
                    fileURL: nextFileURL,
                    posterURL: nextPosterURL,
                    isMuted: savedState.isMuted,
                    isPaused: savedState.isPaused,
                    volume: savedState.volume,
                    volumeByScreen: savedState.volumeByScreen,
                    volumeByScreenFingerprint: savedState.volumeByScreenFingerprint,
                    usesSharedVideoDecoder: savedState.usesSharedVideoDecoder,
                    videoScreenIDs: savedState.videoScreenIDs,
                    videoScreenFingerprints: savedState.videoScreenFingerprints,
                    videoURLs: nextVideoURLs,
                    videoURLsByFingerprint: nextVideoURLsByFP,
                    posterURLs: nextPosterURLs,
                    posterURLsByFingerprint: nextPosterURLsByFP
                )
                if let encoded = try? JSONEncoder().encode(updatedState) {
                    defaults.set(encoded, forKey: stateKey)
                }
            }
        }

        if memoryStateChanged && hasActiveVideoWallpaper && !BackgroundRuntimeRole.isRemoteUI {
            persistState()
        }

        // 4. 活跃视频路径命中且动态锁屏开启时，同步新路径到锁屏扩展以保持 SHA-256 sourceID 对齐
        //    （绝不重启 WallpaperAgent，也不中断当前健康的 AVPlayer 播放）
        if activeVideoPathMatched,
           !BackgroundRuntimeRole.isRemoteUI,
           #available(macOS 26.0, *),
           shouldPreserveLockScreenWallpaperSelection {
            syncAllDisplayVideosToExtension()
        }
    }

    @objc private func handleScreenParametersChanged() {
        // ⚠️ NSNotification 回调可能不在主线程，dispatch 到主线程
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let currentScreenConfigurations = Set(
                NSScreen.screens.map(ScreenConfigurationSignature.init(screen:))
            )
            let displayConfigurationChanged =
                currentScreenConfigurations != self.lastObservedScreenConfigurations
            self.lastObservedScreenConfigurations = currentScreenConfigurations
            // 同签名连续通知降级为 debug：布局没变时不再写 ERROR（见成员变量注释）。
            // 这里已在主队列上（函数开头 dispatch 到 main），无并发访问。
            let screenSignature = NSScreen.screens
                .map(\.wallpaperScreenIdentifier)
                .joined(separator: ",")
            let isRepeatedLog = screenSignature == self.lastLoggedScreenSignature
                && Date().timeIntervalSince(self.lastLoggedScreenSignatureAt) < 15
            let screenParametersMetadata: [String: Any] = [
                "active": self.hasActiveVideoWallpaper,
                "windows": self.windows.keys.sorted().joined(separator: ","),
                "targetIDs": self.videoTargetScreenIDs.sorted().joined(separator: ","),
                "currentScreens": screenSignature,
                "displayConfigurationChanged": displayConfigurationChanged
            ]
            if isRepeatedLog {
                AppLogger.debug(.wallpaper, "Video wallpaper screen parameters changed (重复通知已合并)", metadata: screenParametersMetadata)
            } else {
                self.lastLoggedScreenSignature = screenSignature
                self.lastLoggedScreenSignatureAt = Date()
                AppLogger.error(.wallpaper, "Video wallpaper screen parameters changed", metadata: screenParametersMetadata)
            }
            if #available(macOS 26.0, *), displayConfigurationChanged {
                LockScreenWallpaperService.shared.syncDisplayInstancesToSocketServer()
            }
            if self.externalRenderingActive {
                guard self.hasActiveVideoWallpaper else {
                    self.pendingExternalDisplayConfigurationChanged = false
                    return
                }
                self.pendingExternalDisplayConfigurationChanged =
                    self.pendingExternalDisplayConfigurationChanged || displayConfigurationChanged
                self.pendingRebuildWorkItem?.cancel()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.externalRenderingActive,
                          self.hasActiveVideoWallpaper else {
                        self?.pendingExternalDisplayConfigurationChanged = false
                        return
                    }
                    let observedDisplayConfigurationChanged =
                        self.pendingExternalDisplayConfigurationChanged
                    self.pendingExternalDisplayConfigurationChanged = false
                    self.relinkDisplayStateForCurrentScreens()
                    guard self.hasEffectiveExternalTargetDisplayChange(
                        displayConfigurationChanged: observedDisplayConfigurationChanged
                    ) else {
                        AppLogger.debug(
                            .wallpaper,
                            "Ignored screen parameter notification for external video renderer because target display configuration is unchanged"
                        )
                        return
                    }
                    Task { @MainActor [weak self] in
                        await self?.reconfigureExternalRendererForCurrentScreens(
                            reason: "screenParametersChanged"
                        )
                    }
                }
                self.pendingRebuildWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: workItem)
                return
            }
            guard self.hasActiveVideoWallpaper else { return }

            // 防抖：延迟执行，避免屏幕参数变化时的频繁重建
            self.pendingRebuildWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }

                if self.hasActiveVideoWallpaper {
                    self.relinkDisplayStateForCurrentScreens()
                }
                // 残留窗口清理不能以 hasActiveVideoWallpaper 为前提：
                // 切到 Scene/Web 后 URL map 已空、守卫原本直接 return，
                // 键已失配的视频窗就永远等不到清理，叠在当前壁纸之上。
                if !self.windows.isEmpty {
                    // NSScreen.screens 在显示器重新枚举期间可能短暂缺屏。
                    // 必须等防抖窗口结束后再清理 orphan，否则一次瞬时抖动
                    // 就会销毁主屏 AVPlayer，且后续恢复不一定能及时重建。
                    self.teardownOrphanedVideoWindowsPreservingRestoreState()
                }

                guard self.hasActiveVideoWallpaper else { return }

                if VideoWallpaperDisplayRecoveryPolicy.shouldRebuildNativePipeline(
                    afterDisplayWake: false,
                    displayConfigurationChanged: displayConfigurationChanged,
                    externalRenderingActive: self.externalRenderingActive
                ) {
                    self.rebuildNativeVideoPipelinesAfterDisplayTransition(
                        reason: "screenParametersChanged"
                    )
                    return
                }

                guard self.hasEffectiveTargetDisplayChange() else {
                    if self.synchronizeExistingWindowFramesToCurrentScreens() {
                        NSLog("[VideoWallpaperManager] Synchronized existing window frames after screen parameter notification")
                    }
                    NSLog("[VideoWallpaperManager] Ignored screen parameter notification because target display configuration is unchanged")
                    return
                }

                do {
                    try self.rebuildWindows()
                } catch {
                    NSLog("[VideoWallpaperManager] Failed to rebuild windows: \(error.localizedDescription)")
                }
            }
            self.pendingRebuildWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: workItem)
        }
    }

    /// 拆掉已断开显示器上的视频窗口/播放器，但保留 fingerprint 级 URL 映射供重插恢复。
    /// 与 `discardPersistedWallpaperState` 不同：后者会忘掉该屏关联。
    private func teardownOrphanedVideoWindowsPreservingRestoreState() {
        let currentScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let orphanWindowIDs = windows.keys.filter { !currentScreenIDs.contains($0) }
        guard !orphanWindowIDs.isEmpty else {
            // 目标 ID 仍可能指着已断屏；收敛到在线集合，fingerprint 映射保留
            videoTargetScreenIDs = videoTargetScreenIDs.intersection(currentScreenIDs)
            for screen in NSScreen.screens {
                if videoTargetScreenFingerprints.contains(screen.wallpaperScreenFingerprint) {
                    videoTargetScreenIDs.insert(screen.wallpaperScreenIdentifier)
                }
            }
            return
        }

        AppLogger.error(.wallpaper, "Video tearing down orphaned windows after disconnect", metadata: [
            "orphanScreens": orphanWindowIDs.sorted().joined(separator: ","),
            "currentScreens": currentScreenIDs.sorted().joined(separator: ",")
        ])

        for screenID in orphanWindowIDs {
            teardownWindow(for: screenID)
            // 运行时 screenID 映射可清；fingerprint 级保留以便重插
            videoURLByScreen.removeValue(forKey: screenID)
            posterURLByScreen.removeValue(forKey: screenID)
            volumeByScreen.removeValue(forKey: screenID)
            videoTargetScreenIDs.remove(screenID)
            onEndModeScreens.remove(screenID)
        }

        for screen in NSScreen.screens {
            if videoTargetScreenFingerprints.contains(screen.wallpaperScreenFingerprint) {
                videoTargetScreenIDs.insert(screen.wallpaperScreenIdentifier)
            }
        }
        syncCurrentVideoURL()
        currentPosterURL = posterURLByScreen.values.first ?? posterURLByScreenFingerprint.values.first
    }

    /// 把贴在同一块物理屏上、但键已失配的窗口收敛到当前 screenID。
    ///
    /// 睡眠/重插后 CGDirectDisplayID 会重新编号：旧键窗口仍贴在该屏上，而按
    /// screenID 的拆窗/复用路径全部找不到它（stopNativeVideoWallpaperOnly 的
    /// fingerprint 兜底要求旧键仍能解析到当前屏）。若 frame 又因分辨率/排列
    /// 变化对不上，existingVideoWindowEntry 兜底 miss 后 createWindow 会在
    /// 同一块屏上再建一层 → 用户看到两个动态壁纸叠加。
    /// 匹配兜底顺序：fingerprint → frame 近似相等 → window.screen 实际贴附屏
    /// （2026-09-19 用户日志实证：唤醒重编号后前两条同时失效，窗口永远拆不掉）。
    ///
    /// 在 apply/stop 入口幂等调用：贴在目标屏上的异键窗口，单窗 rekey 到当前键
    /// （保住"旧层保留到新层首帧就绪"的复用路径），已叠成多层的其余直接拆毁。
    /// 键仍能解析到当前屏的窗口属于别的屏，一律不动——睡眠期 WindowServer 可能
    /// 把窗口临时钳制到别的屏，此时按 frame 拆会误伤其它屏的活窗口。
    private func reconcileMisKeyedVideoWindows(for targetScreens: [NSScreen]) {
        guard !windows.isEmpty else { return }
        let currentScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))

        for screen in targetScreens {
            let screenID = screen.wallpaperScreenIdentifier
            let screenFingerprint = screen.wallpaperScreenFingerprint

            var misKeyedEntries: [(key: String, window: NSWindow)] = []
            for (key, window) in windows {
                guard key != screenID else { continue }
                let fingerprintMatches = windowFingerprintByScreenID[key].map {
                    WallpaperScreenIdentity.fingerprintsMatch($0, screenFingerprint)
                        && ($0 == screenFingerprint || NSScreen.screens.filter {
                            WallpaperScreenIdentity.fingerprintsMatch(
                                $0.wallpaperScreenFingerprint,
                                screenFingerprint
                            )
                        }.count == 1)
                } ?? false
                let framesMatch = framesApproximatelyEqual(window.frame, screen.frame)
                // 睡眠唤醒/重插后 CGDirectDisplayID 重编号会同时改写 fingerprint 与
                // frame；最后按窗口实际贴附的物理屏兜底（window.screen 由 WindowServer
                // 实时给出），否则旧键窗口对所有拆窗/复用路径永久不可达。
                let windowOnTargetScreen: Bool
                if let hostScreen = window.screen {
                    windowOnTargetScreen = hostScreen === screen
                        || hostScreen.wallpaperScreenIdentifier == screenID
                        || hostScreen.wallpaperScreenFingerprint == screenFingerprint
                } else {
                    windowOnTargetScreen = false
                }
                // A stale window may still have a key that WindowServer has
                // reused for another display. Keep the safety rule for a live
                // window belonging to a different physical screen, but allow a
                // creation-time fingerprint match to cross that reused key.
                if currentScreenIDs.contains(key),
                   !fingerprintMatches,
                   !windowOnTargetScreen {
                    continue
                }
                if fingerprintMatches || framesMatch || windowOnTargetScreen {
                    misKeyedEntries.append((key, window))
                }
            }
            guard !misKeyedEntries.isEmpty else { continue }

            if windows[screenID] == nil, let first = misKeyedEntries.first {
                AppLogger.error(.wallpaper, "Reconciling mis-keyed video window onto current screen", metadata: [
                    "staleScreenID": first.key,
                    "currentScreenID": screenID
                ])
                rekeyVideoWindowState(from: first.key, to: screenID)
                misKeyedEntries.removeFirst()
            }
            for entry in misKeyedEntries {
                AppLogger.error(.wallpaper, "Tearing down stacked mis-keyed video window", metadata: [
                    "staleScreenID": entry.key,
                    "currentScreenID": screenID
                ])
                teardownWindow(for: entry.key)
                videoURLByScreen.removeValue(forKey: entry.key)
                posterURLByScreen.removeValue(forKey: entry.key)
                volumeByScreen.removeValue(forKey: entry.key)
                nativePausedScreenIDs.remove(entry.key)
                videoTargetScreenIDs.remove(entry.key)
                onEndModeScreens.remove(entry.key)
            }
        }
    }

    @objc private func handleScreensDidSleep() {
        // ⚠️ NSWorkspace 通知可能不在主线程，dispatch 到主线程
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.screensSleeping = true
            self.staleScreenLockReconcileTask?.cancel()
            self.pendingWakeRebuildWorkItem?.cancel()
            if self.externalRenderingActive {
                // helper 直接消费 LockScreenWallpaperService 的统一状态。
                self.markExternalRendererSuspended()
                return
            }
            // 「屏幕休眠时：继续播放」策略下不主动暂停播放器：
            // 屏幕熄灭期间本就没有可见输出，唤醒后按休眠前状态继续。
            guard DynamicWallpaperAutoPauseManager.shared.displaySleepPolicy == .pause else { return }
            for player in self.players.values {
                player.pause()
                player.rate = 0
            }
        }
    }

    @objc private func handleScreensDidWake() {
        // ⚠️ NSWorkspace 通知可能不在主线程，dispatch 到主线程
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.screensSleeping = false
            self.systemSleeping = false
            // 合盖唤醒常丢失 com.apple.screenIsUnlocked，isScreenLocked 会残留 true
            // 把播放器永久压在 rate=0；用会话状态做单向对账复位。
            self.scheduleStaleScreenLockReconcile(source: "screensWake")
            AppLogger.error(.wallpaper, "视频唤醒恢复开始", metadata: [
                "source": "screensWake",
                "screens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ","),
                "windows": self.windows.keys.sorted().joined(separator: ","),
                "active": self.hasActiveVideoWallpaper,
                "paused": self.isPaused,
                "locked": self.isScreenLocked
            ])
            if #available(macOS 26.0, *) {
                LockScreenWallpaperService.shared.syncDisplayInstancesToSocketServer()
                LockScreenWallpaperService.shared.reconcilePlaybackStateAfterWake(
                    source: "videoManagerScreensWake"
                )
            }
            if #available(macOS 26.0, *), self.externalRenderingActive {
                self.scheduleExternalRendererWakeRecovery(
                    reason: "screensWake",
                    reconfigureDisplays: true
                )
            }

            // 屏幕唤醒时防抖重建
            self.pendingWakeRebuildWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                if self.hasActiveVideoWallpaper {
                    if self.externalRenderingActive {
                        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
                        if #available(macOS 26.0, *) {
                            // The serialized wake recovery task owns external
                            // renderer health checks and reconfiguration.
                            return
                        }
                        Task { @MainActor [weak self] in
                            await self?.reconfigureExternalRendererForCurrentScreens(
                                reason: "screensWake"
                            )
                        }
                        return
                    }
                    if VideoWallpaperDisplayRecoveryPolicy.shouldRebuildNativePipeline(
                        afterDisplayWake: true,
                        displayConfigurationChanged: false,
                        externalRenderingActive: self.externalRenderingActive
                    ) {
                        self.rebuildNativeVideoPipelinesAfterDisplayTransition(
                            reason: "screensWake"
                        )
                    }
                }
                // 重新评估自动暂停状态，避免 AutoPause 之前暂停的屏幕被错误恢复
                DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()

                // 二次延迟重建：外接显示器可能 1~3 秒后才被 macOS 完全枚举
                // 记录当前缺失指纹的屏幕，稍后重试
                let missingFingerprints = self.videoTargetScreenFingerprints.subtracting(
                    Set(NSScreen.screens.map { $0.wallpaperScreenFingerprint })
                )
                if !missingFingerprints.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        guard let self = self, self.hasActiveVideoWallpaper else { return }
                        if self.externalRenderingActive {
                            Task { @MainActor [weak self] in
                                await self?.reconfigureExternalRendererForCurrentScreens(
                                    reason: "screensWakeDelayed"
                                )
                            }
                            return
                        }
                        self.relinkDisplayStateForCurrentScreens()
                        let retryScreens = NSScreen.screens.filter { screen in
                            missingFingerprints.contains(screen.wallpaperScreenFingerprint) &&
                            self.windows[screen.wallpaperScreenIdentifier] == nil
                        }
                        for screen in retryScreens {
                            try? self.rebuildWindows(targetScreen: screen)
                        }
                        if !retryScreens.isEmpty {
                            AppLogger.error(.wallpaper, "视频唤醒后显示器晚到，已补重建", metadata: [
                                "source": "screensWake",
                                "screens": retryScreens.count
                            ])
                        }
                    }
                }
                self.scheduleWakePlaybackWatchdog(reason: "screensWake")
            }
            self.pendingWakeRebuildWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }
    }

    @objc private func handleSystemWillSleep() {
        // 系统休眠前暂停所有播放
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.systemSleeping = true
            self.staleScreenLockReconcileTask?.cancel()
            self.pendingWakeRebuildWorkItem?.cancel()
            if self.externalRenderingActive {
                // helper 直接消费 LockScreenWallpaperService 的统一状态。
                self.markExternalRendererSuspended()
                return
            }
            // 与 screensDidSleep 一致：「屏幕休眠时：继续播放」策略下不主动暂停。
            guard DynamicWallpaperAutoPauseManager.shared.displaySleepPolicy == .pause else { return }
            for player in self.players.values {
                player.pause()
                player.rate = 0
            }
        }
    }

    @objc private func handleSystemDidWake() {
        // 系统唤醒后防抖重建并恢复播放
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.systemSleeping = false
            if LockScreenWallpaperService.hasAwakeDisplay { self.screensSleeping = false }
            guard !self.screensSleeping else { return }
            self.scheduleStaleScreenLockReconcile(source: "systemWake")
            AppLogger.error(.wallpaper, "视频唤醒恢复开始", metadata: [
                "source": "systemWake",
                "screens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ","),
                "windows": self.windows.keys.sorted().joined(separator: ","),
                "active": self.hasActiveVideoWallpaper,
                "paused": self.isPaused,
                "locked": self.isScreenLocked
            ])
            if #available(macOS 26.0, *) {
                LockScreenWallpaperService.shared.syncDisplayInstancesToSocketServer()
                LockScreenWallpaperService.shared.reconcilePlaybackStateAfterWake(
                    source: "videoManagerSystemWake"
                )
            }
            if #available(macOS 26.0, *), self.externalRenderingActive {
                self.scheduleExternalRendererWakeRecovery(
                    reason: "systemWake",
                    reconfigureDisplays: true
                )
            }

            self.pendingWakeRebuildWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                if self.hasActiveVideoWallpaper {
                    if self.externalRenderingActive {
                        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
                        if #available(macOS 26.0, *) {
                            // The serialized wake recovery task owns external
                            // renderer health checks and reconfiguration.
                            return
                        }
                        Task { @MainActor [weak self] in
                            await self?.reconfigureExternalRendererForCurrentScreens(
                                reason: "systemWake"
                            )
                        }
                        return
                    }
                    if VideoWallpaperDisplayRecoveryPolicy.shouldRebuildNativePipeline(
                        afterDisplayWake: true,
                        displayConfigurationChanged: false,
                        externalRenderingActive: self.externalRenderingActive
                    ) {
                        self.rebuildNativeVideoPipelinesAfterDisplayTransition(
                            reason: "systemWake"
                        )
                    }
                }
                // 唤醒后立即重新评估自动暂停状态，避免 AutoPause 之前暂停的屏幕被错误恢复导致闪烁
                DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()

                // 二次延迟重建：外接显示器可能 1~3 秒后才被 macOS 完全枚举
                let missingFingerprints = self.videoTargetScreenFingerprints.subtracting(
                    Set(NSScreen.screens.map { $0.wallpaperScreenFingerprint })
                )
                if !missingFingerprints.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        guard let self = self, self.hasActiveVideoWallpaper else { return }
                        self.relinkDisplayStateForCurrentScreens()
                        let retryScreens = NSScreen.screens.filter { screen in
                            missingFingerprints.contains(screen.wallpaperScreenFingerprint) &&
                            self.windows[screen.wallpaperScreenIdentifier] == nil
                        }
                        for screen in retryScreens {
                            try? self.rebuildWindows(targetScreen: screen)
                        }
                        if !retryScreens.isEmpty {
                            AppLogger.error(.wallpaper, "视频唤醒后显示器晚到，已补重建", metadata: [
                                "source": "systemWake",
                                "screens": retryScreens.count
                            ])
                        }
                    }
                }
                self.scheduleWakePlaybackWatchdog(reason: "systemWake")
            }
            self.pendingWakeRebuildWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }
    }

    // MARK: - 唤醒恢复：锁屏标记对账 + 播放推进校验

    /// 合盖唤醒后 `com.apple.screenIsUnlocked` 可能丢失，`isScreenLocked` 会残留 true，
    /// 播放器被锁屏时的 pause 永久压住。这里用会话字典做**单向**对账：只有
    /// 「本地标记锁屏、会话明确未锁屏」才复位；反方向不碰，避免解锁瞬间会话
    /// 字典仍报旧值时被误判回锁屏（与 LockScreenWallpaperService 同一套口径）。
    private func scheduleStaleScreenLockReconcile(source: String) {
        guard isScreenLocked, !externalRenderingActive, !isTerminating else { return }
        staleScreenLockReconcileTask?.cancel()
        staleScreenLockReconcileTask = Task { @MainActor [weak self] in
            let delays: [UInt64] = [300_000_000, 900_000_000, 1_800_000_000]
            for delay in delays {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled else { return }
                guard self.isScreenLocked else { return }
                if self.clearStaleScreenLockIfSessionUnlocked(source: source) { return }
            }
            self?.staleScreenLockReconcileTask = nil
        }
    }

    @discardableResult
    private func clearStaleScreenLockIfSessionUnlocked(source: String) -> Bool {
        guard isScreenLocked, !externalRenderingActive, !isTerminating else { return false }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let sessionScreenLocked = LockScreenWallpaperService.sessionLockStatus(session),
              !sessionScreenLocked else {
            return false
        }
        AppLogger.error(.wallpaper, "唤醒后锁屏标记残留，按会话状态复位", metadata: [
            "source": source
        ])
        isScreenLocked = false
        if #available(macOS 26.0, *) {
            reconcileExtensionStateAfterUnlock()
            LockScreenWallpaperService.shared.reconcilePlaybackStateAfterWake(
                source: "videoManagerStaleLockReconcile"
            )
        }
        resumeNativePlayersAfterUnlock(source: "staleLockReconcile")
        return true
    }

    /// 不用 isPaused(on:) 判定播放意图：它也会把 AVFoundation 自行降到 0 的速率算作暂停。
    private func canCheckPlayback(screenID: String, player: AVQueuePlayer) -> Bool {
        // 换壁纸期间旧窗口可能仍留在桌面。采样前后都要只读复核目标，不能触发屏幕重关联。
        guard hasActiveVideoWallpaper, !externalRenderingActive, !isTerminating, !systemSleeping, !screensSleeping,
              !isRebuilding, !userRequestedPause, shouldPlayNativeVideo(for: screenID),
              players[screenID] === player, presentedVideoScreenIDs.contains(screenID),
              !pendingCrossTypeVideoScreenIDs.contains(screenID), playerItemObserverTokens[screenID] == nil,
              pendingGlobalTransitionPlayer == nil, globalTransitionResourceCleanup == nil,
              let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
              isVideoWallpaperTarget(screen),
              let view = windows[screenID]?.contentView as? WallpaperVideoContainerView,
              !view.hasPreparedPlayerTransitionInFlight, view.playerLayer.player === player else { return false }
        if let fingerprint = windowFingerprintByScreenID[screenID],
           nativePausedScreenFingerprints.contains(fingerprint) { return false }
        // 播完即换会主动停在首帧等待调度器，不能从另一块共享屏抢先续播。
        return VideoPlaybackResumePolicy.isPlaybackActive(
            onEndModeScreens: onEndModeScreens, screenIDs: screenIDsReferencingPlayer(player)
        )
    }

    /// 合并连续的前台/速率变化，不让频繁切应用把在途校验一直推迟。
    private func scheduleWakePlaybackWatchdog(reason: String, coalesce: Bool = false) {
        guard !externalRenderingActive, hasActiveVideoWallpaper, !isTerminating else { return }
        if coalesce {
            guard !players.isEmpty, !systemSleeping, !screensSleeping, !isPaused, !userRequestedPause else { return }
            if let task = wakePlaybackWatchdogTask, !task.isCancelled { return }
        }
        wakePlaybackWatchdogGeneration &+= 1
        let generation = wakePlaybackWatchdogGeneration
        wakePlaybackWatchdogTask?.cancel()
        wakePlaybackWatchdogTask = Task { @MainActor [weak self] in
            defer {
                if self?.wakePlaybackWatchdogGeneration == generation {
                    self?.wakePlaybackWatchdogTask = nil
                }
            }
            try? await Task.sleep(
                nanoseconds: UInt64(Self.wakePlaybackWatchdogDelay * 1_000_000_000)
            )
            guard let self, !Task.isCancelled,
                  self.wakePlaybackWatchdogGeneration == generation else { return }
            await self.runWakePlaybackWatchdog(reason: reason, generation: generation)
        }
    }

    private func runWakePlaybackWatchdog(reason: String, generation: UInt64) async {
        guard !externalRenderingActive, !isTerminating, hasActiveVideoWallpaper,
              !systemSleeping, !screensSleeping else { return }
        // 解锁可能晚于唤醒后的三轮对账。前台切换只触发复核，不能替代会话的解锁证据。
        if isScreenLocked, !userRequestedPause, !isPaused,
           (reason == "appActivated" || reason == "desktopVisible" || reason == "manualResume"),
           LockScreenWallpaperService.hasAwakeDisplay {
            clearStaleScreenLockIfSessionUnlocked(source: reason)
        }
        guard !isScreenLocked else {
            AppLogger.debug(.wallpaper, "唤醒播放校验跳过：仍处于锁屏", metadata: ["reason": reason])
            return
        }
        // 自动暂停残留只诊断不硬清：真正的恢复由 AutoPause 的 reevaluate 决定，
        // 直接改 isPaused 会误放行本该暂停的屏。
        if isPaused, !userRequestedPause,
           reason == "screenUnlocked" || reason == "screensWake" || reason == "systemWake" {
            AppLogger.error(.wallpaper, "唤醒后发现全局暂停闸门残留", metadata: [
                "reason": reason
            ])
            DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
        }

        var candidates: [(screenID: String, player: AVQueuePlayer, item: AVPlayerItem, seconds: Double, retried: Bool)] = []
        var sampled = Set<ObjectIdentifier>()
        for (screenID, player) in players {
            guard canCheckPlayback(screenID: screenID, player: player),
                  let item = player.currentItem, sampled.insert(ObjectIdentifier(player)).inserted else { continue }
            let unexpectedPause = player.rate == 0
            if unexpectedPause {
                // 内置盘为首帧关闭了防卡顿等待。缓冲耗尽时 AVPlayer 会转为 .paused，
                // 不会自行恢复。仅在异常停播后启用等待，并按该视频原速续播。
                AppLogger.error(.wallpaper, "原生视频意外停播，按原速恢复", metadata: [
                    "reason": reason, "screenID": screenID, "itemStatus": item.status.rawValue,
                    "timeControlStatus": player.timeControlStatus.rawValue, "bufferEmpty": item.isPlaybackBufferEmpty
                ])
                player.automaticallyWaitsToMinimizeStalling = true
                playWallpaperPlayer(player, screenID: screenID)
                objectWillChange.send()
            }
            candidates.append((screenID, player, item, player.currentTime().seconds, unexpectedPause))
        }
        guard !candidates.isEmpty else { return }

        do {
            try await Task.sleep(
                nanoseconds: UInt64(Self.wakePlaybackSampleWindow * 1_000_000_000)
            )
        } catch {
            return
        }
        guard !Task.isCancelled, wakePlaybackWatchdogGeneration == generation else { return }

        var stalledScreenIDs: [String] = []
        var timeline: [String] = []
        var stoppedDuringSample = false
        defer {
            if stoppedDuringSample, wakePlaybackWatchdogGeneration == generation, !Task.isCancelled {
                scheduleWakePlaybackWatchdog(reason: "unexpectedZeroRate")
            }
        }
        for candidate in candidates {
            guard canCheckPlayback(screenID: candidate.screenID, player: candidate.player) else { continue }
            // 采样期间刚降速的通知已被合并，补一次校验，先尝试续播而不是拆窗。
            if !candidate.retried, candidate.player.rate == 0 {
                stoppedDuringSample = true
                continue
            }
            // Looper 正常绕回也会换 item；缓冲等待不是解码器卡死。
            guard candidate.player.currentItem === candidate.item,
                  candidate.player.timeControlStatus != .waitingToPlayAtSpecifiedRate else { continue }
            let after = candidate.player.currentTime().seconds
            guard candidate.seconds.isFinite, after.isFinite, after >= candidate.seconds else { continue }
            let advanced = (after - candidate.seconds) >= Self.wakePlaybackMinimumAdvance
            if advanced {
                // 唤醒/解锁交接遗留的封面只能在真实画面可用后撤走。
                for owner in screenIDsReferencingPlayer(candidate.player) {
                    guard let view = windows[owner]?.contentView as? WallpaperVideoContainerView,
                          view.isShowingPoster, view.playerLayer.isReadyForDisplay,
                          canCheckPlayback(screenID: owner, player: candidate.player) else { continue }
                    hidePosterImage(for: owner)
                }
            } else if windows[candidate.screenID]?.occlusionState.contains(.visible) == true {
                stalledScreenIDs.append(candidate.screenID)
                timeline.append(
                    "\(candidate.screenID):\(String(format: "%.2f", candidate.seconds))→\(String(format: "%.2f", after))"
                )
            }
        }
        guard !stalledScreenIDs.isEmpty else { return }

        AppLogger.error(.wallpaper, "原生视频时间轴未推进", metadata: [
            "reason": reason,
            "screens": stalledScreenIDs.sorted().joined(separator: ","),
            "timeline": timeline.joined(separator: " "),
            "paused": isPaused,
            "locked": isScreenLocked
        ])
        guard !isScreenLocked, !externalRenderingActive else { return }
        for screenID in stalledScreenIDs.sorted() {
            rebuildStalledVideoPipeline(screenID: screenID, reason: reason)
        }
    }

    /// 拆掉停滞屏的窗口并重建解码管线。共享解码管线时绝不为了单屏重建拆整条
    /// 管线（会让引用同一 player 的其它屏一起黑屏），只记日志留给下次设置壁纸。
    private func rebuildStalledVideoPipeline(screenID: String, reason: String) {
        guard let player = players[screenID], canCheckPlayback(screenID: screenID, player: player) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        stallRebuildCooldownUntil = stallRebuildCooldownUntil.filter { $0.value > now }
        guard stallRebuildCooldownUntil[screenID] == nil else { return }
        let ownerCount = screenIDsReferencingPlayer(player).count
        guard ownerCount <= 1 else {
            AppLogger.error(.wallpaper, "唤醒停滞屏使用共享解码管线，跳过重建", metadata: [
                "screenID": screenID,
                "owners": ownerCount,
                "reason": reason
            ])
            return
        }
        stallRebuildCooldownUntil[screenID] = now + 30
        AppLogger.error(.wallpaper, "重建停滞屏的解码管线", metadata: [
            "screenID": screenID,
            "reason": reason
        ])
        teardownWindow(for: screenID)
        rebuildStalledVideoPipelineAsync(screenID: screenID, reason: reason)
    }

    private func rebuildStalledVideoPipelineAsync(screenID: String, reason: String) {
        Task { @MainActor [weak self] in
            for attempt in 0..<3 {
                guard let self, !Task.isCancelled, !self.isTerminating else { return }
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled else { return }
                }
                guard !self.isTerminating, !self.externalRenderingActive,
                      self.hasActiveVideoWallpaper, self.windows[screenID] == nil else { return }
                guard let screen = NSScreen.screens.first(where: {
                    $0.wallpaperScreenIdentifier == screenID
                }) else {
                    AppLogger.error(.wallpaper, "唤醒停滞屏已离线，放弃重建", metadata: [
                        "screenID": screenID,
                        "reason": reason
                    ])
                    return
                }
                guard self.isVideoWallpaperTarget(screen) else { return }
                do {
                    try self.rebuildWindows(targetScreen: screen)
                } catch {
                    AppLogger.error(.wallpaper, "唤醒停滞屏重建失败", metadata: [
                        "screenID": screenID,
                        "attempt": attempt + 1,
                        "error": error.localizedDescription
                    ])
                }
                if self.windows[screenID] != nil { return }
            }
            AppLogger.error(.wallpaper, "唤醒停滞屏三次重建后仍无窗口", metadata: [
                "screenID": screenID,
                "reason": reason
            ])
        }
    }

    private func relinkDisplayStateForCurrentScreens() {
        let currentScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        videoTargetScreenIDs = videoTargetScreenIDs.intersection(currentScreenIDs)

        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint

            if WallpaperScreenIdentity.containsFingerprint(
                videoTargetScreenFingerprints,
                matching: fingerprint
            ) {
                videoTargetScreenIDs.insert(screenID)
            }
            if let videoURL = WallpaperScreenIdentity.value(
                in: videoURLByScreenFingerprint,
                forFingerprint: fingerprint
            ) {
                videoURLByScreen[screenID] = videoURL
            }
            if let posterURL = WallpaperScreenIdentity.value(
                in: posterURLByScreenFingerprint,
                forFingerprint: fingerprint
            ) {
                posterURLByScreen[screenID] = posterURL
            }
            if let screenVolume = WallpaperScreenIdentity.value(
                in: volumeByScreenFingerprint,
                forFingerprint: fingerprint
            ) {
                volumeByScreen[screenID] = screenVolume
            }
        }

        // screenID 会在睡眠/热插拔后变化；把按屏暂停状态一起迁移，
        // 否则新建播放器时会把原来暂停的屏重新启动。
        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint
            if nativePausedScreenIDs.contains(screenID)
                || nativePausedScreenIDs.contains(fingerprint)
                || nativePausedScreenFingerprints.contains(fingerprint) {
                nativePausedScreenIDs.insert(screenID)
                nativePausedScreenFingerprints.insert(fingerprint)
            }
        }

        rematerializeExternalScreenIdentitySets()
        migrateSingleActiveVideoWallpaperToCurrentScreenIfNeeded()
        syncCurrentVideoURL()
    }

    /// Sleep/replug can mint a new NSScreenNumber for the same physical display.
    /// Move live/owned/pending sets onto the current identifier so the next set
    /// still treats the child window as a replacement instead of a new black window.
    private func rematerializeExternalScreenIdentitySets() {
        func rematerialize(_ ids: Set<String>) -> Set<String> {
            var next = ids
            for screen in NSScreen.screens {
                let screenID = screen.wallpaperScreenIdentifier
                let fingerprint = screen.wallpaperScreenFingerprint
                if ids.contains(screenID) || ids.contains(fingerprint) {
                    next.insert(screenID)
                }
            }
            return next
        }

        func remapKeyed<Value>(_ map: [String: Value]) -> [String: Value] {
            var next = map
            for screen in NSScreen.screens {
                let screenID = screen.wallpaperScreenIdentifier
                let fingerprint = screen.wallpaperScreenFingerprint
                if next[screenID] == nil, let value = map[fingerprint] {
                    next[screenID] = value
                }
            }
            return next
        }

        externalOwnedScreenIDs = rematerialize(externalOwnedScreenIDs)
        externalPresentedScreenIDs = rematerialize(externalPresentedScreenIDs)
        externalFirstFrameReadyScreenIDs = rematerialize(externalFirstFrameReadyScreenIDs)
        externalPendingCommitScreenIDs = rematerialize(externalPendingCommitScreenIDs)
        externalPausedScreenIDs = remapKeyed(Dictionary(
            uniqueKeysWithValues: externalPausedScreenIDs.map { ($0, true) }
        )).filter(\.value).keys.reduce(into: Set<String>()) { $0.insert($1) }
        externalRequestIDByScreenID = remapKeyed(externalRequestIDByScreenID)
        externalCropRevisionByScreenID = remapKeyed(externalCropRevisionByScreenID)
    }

    private func migrateSingleActiveVideoWallpaperToCurrentScreenIfNeeded() {
        guard NSScreen.screens.count == 1,
              let currentScreen = NSScreen.screens.first,
              hasActiveVideoWallpaper else {
            return
        }

        let currentScreenID = currentScreen.wallpaperScreenIdentifier
        let currentFingerprint = currentScreen.wallpaperScreenFingerprint
        let matchedCurrentTarget =
        videoTargetScreenIDs.contains(currentScreenID) ||
        videoTargetScreenFingerprints.contains(currentFingerprint)

        guard !matchedCurrentTarget else { return }

        let candidateVideoURLs = ([currentVideoURL] + Array(videoURLByScreen.values) + Array(videoURLByScreenFingerprint.values))
            .compactMap { $0 }
        let uniqueVideoURLKeys = Set(candidateVideoURLs.map { $0.standardizedFileURL.absoluteString })
        guard uniqueVideoURLKeys.count <= 1 else {
            NSLog("[VideoWallpaperManager] Skipped single-display migration because multiple video sources are active")
            return
        }

        let activeVideoURL =
        currentVideoURL ??
        videoURLByScreen.values.first ??
        videoURLByScreenFingerprint.values.first
        guard let activeVideoURL else { return }

        let activePosterURL =
        posterURLByScreen.values.first ??
        posterURLByScreenFingerprint.values.first ??
        currentPosterURL

        videoTargetScreenIDs = [currentScreenID]
        videoTargetScreenFingerprints = [currentFingerprint]
        videoURLByScreen[currentScreenID] = activeVideoURL
        videoURLByScreenFingerprint[currentFingerprint] = activeVideoURL

        if let activePosterURL {
            posterURLByScreen[currentScreenID] = activePosterURL
            posterURLByScreenFingerprint[currentFingerprint] = activePosterURL
        }

        if let currentVolume = volumeByScreen.values.first ?? volumeByScreenFingerprint.values.first {
            volumeByScreen[currentScreenID] = currentVolume
            volumeByScreenFingerprint[currentFingerprint] = currentVolume
        }

        NSLog("[VideoWallpaperManager] Migrated active video wallpaper to current single display after display topology change")
    }

    private func currentTargetScreenConfigurations() -> [ScreenConfigurationSignature] {
        screensForVideoWallpaperTargets()
            .map(ScreenConfigurationSignature.init(screen:))
            .sorted { $0.screenID < $1.screenID }
    }

    private func hasEffectiveTargetDisplayChange() -> Bool {
        let currentConfigurations = currentTargetScreenConfigurations()

        if windows.isEmpty {
            return true
        }

        let currentScreenIDs = Set(currentConfigurations.map(\.screenID))
        if Set(windows.keys) != currentScreenIDs {
            return true
        }

        return currentConfigurations != lastAppliedScreenConfigurations
    }

    private func hasEffectiveExternalTargetDisplayChange(
        displayConfigurationChanged: Bool = false
    ) -> Bool {
        let currentConfigurations = currentTargetScreenConfigurations()
        let targetScreenIDs = Set(externalTargetScreens().map(\.wallpaperScreenIdentifier))
        return VideoWallpaperDisplayRecoveryPolicy.shouldReconfigureExternalRenderer(
            displayConfigurationChanged: displayConfigurationChanged,
            rendererIsRunning: externalRenderer.isRunning,
            currentTargetConfigurations: currentConfigurations,
            lastAppliedConfigurations: lastAppliedScreenConfigurations,
            targetScreenIDs: targetScreenIDs,
            liveVideoScreenIDs: externalLiveVideoScreenIDs
        )
    }

    private func repairWindowsForCurrentDisplayConfiguration(reason: String) {
        if externalRenderingActive {
            relinkDisplayStateForCurrentScreens()
            guard hasEffectiveExternalTargetDisplayChange() else {
                return
            }
            Task { @MainActor [weak self] in
                await self?.reconfigureExternalRendererForCurrentScreens(reason: reason)
            }
            return
        }

        relinkDisplayStateForCurrentScreens()

        if hasEffectiveTargetDisplayChange() {
            do {
                try rebuildWindows()
            } catch {
                NSLog("[VideoWallpaperManager] Failed to rebuild windows after \(reason): \(error.localizedDescription)")
            }
            return
        }

        if synchronizeExistingWindowFramesToCurrentScreens() {
            NSLog("[VideoWallpaperManager] Synchronized existing window frames after \(reason)")
        }

        let targetScreens = screensForVideoWallpaperTargets()
        for screen in targetScreens {
            let screenID = screen.wallpaperScreenIdentifier
            if windows[screenID] == nil {
                try? rebuildWindows(targetScreen: screen)
            }
        }
    }

    /// 显示器重新连接/唤醒后，旧 AVPlayer 可能仍然存活，但其 VideoToolbox
    /// drawable 已经绑定到失效的显示输出。单纯调用 `play()` 不会重新建立
    /// 这条管线，表现就是窗口还在但画面停住/黑屏；重启 App 恰好会重新创建
    /// AVQueuePlayer，因此能暂时恢复。
    ///
    /// 这里保留 per-screen 的视频、poster 和暂停状态，只重建原生视频窗口与
    /// AVPlayer/AVPlayerLooper。poster 先作为底图，避免重建期间暴露黑帧。
    private func rebuildNativeVideoPipelinesAfterDisplayTransition(reason: String) {
        guard hasActiveVideoWallpaper, !externalRenderingActive else { return }

        relinkDisplayStateForCurrentScreens()
        teardownOrphanedVideoWindowsPreservingRestoreState()
        let targetScreens = screensForVideoWallpaperTargets()
        guard !targetScreens.isEmpty else {
            AppLogger.error(.wallpaper, "视频管线重建跳过：没有可用目标屏", metadata: [
                "reason": reason,
                "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier)
                    .joined(separator: ","),
                "windows": windows.keys.sorted().joined(separator: ",")
            ])
            return
        }

        let wasPaused = isPaused
        for screen in targetScreens {
            showPosterImage(for: screen.wallpaperScreenIdentifier)
        }

        do {
            try rebuildWindows()
        } catch {
            AppLogger.error(.wallpaper, "视频管线重建失败", metadata: [
                "reason": reason,
                "error": error.localizedDescription
            ])
            return
        }

        if wasPaused {
            for player in players.values {
                player.pause()
                player.rate = 0
            }
            for screen in targetScreens {
                showPosterImage(for: screen.wallpaperScreenIdentifier)
            }
        }

        DynamicWallpaperAutoPauseManager.shared.reevaluateCurrentState()
        AppLogger.error(.wallpaper, "视频管线重建完成", metadata: [
            "reason": reason,
            "screens": String(targetScreens.count),
            "windows": windows.keys.sorted().joined(separator: ","),
            "players": String(players.count),
            "wasPaused": wasPaused
        ])
    }

    /// Rebinds the child renderer after a display reconnect or a resolution
    /// change. The parent process never calls `rebuildWindows()` in this mode.
    private func reconfigureExternalRendererForCurrentScreens(
        reason: String,
        clearExistingRendererState: Bool = true,
        forceNewPipeline: Bool = false,
        recoverUnresponsiveRenderer: Bool = false
    ) async {
        await withExternalRendererTransaction {
            await self.reconfigureExternalRendererForCurrentScreensLocked(
                reason: reason,
                clearExistingRendererState: clearExistingRendererState,
                forceNewPipeline: forceNewPipeline,
                recoverUnresponsiveRenderer: recoverUnresponsiveRenderer
            )
        }
    }

    private func reconfigureExternalRendererForCurrentScreensLocked(
        reason: String,
        clearExistingRendererState: Bool,
        forceNewPipeline: Bool,
        recoverUnresponsiveRenderer: Bool
    ) async {
        guard externalRenderingActive else { return }
        guard externalPendingCommitScreenIDs.isEmpty else {
            AppLogger.info(.wallpaper, "外部视频事务提交中，延后显示器重配置", metadata: [
                "reason": reason,
                "pendingScreens": externalPendingCommitScreenIDs.sorted()
                    .joined(separator: ",")
            ])
            scheduleDelayedExternalRendererReconfigure(
                reason: "\(reason)-afterTransition"
            )
            return
        }

        relinkDisplayStateForCurrentScreens()
        let targets = externalTargetScreens()
        guard !targets.isEmpty else {
            AppLogger.error(.wallpaper, "外部视频重连时没有可用目标屏", metadata: ["reason": reason])
            return
        }
        if !externalRenderer.isRunning {
            guard await externalRenderer.startDaemon() else {
                scheduleExternalRendererRestart(afterExitStatus: -1)
                return
            }
        } else {
            await externalRenderer.reconcileChildRenderers()
            if recoverUnresponsiveRenderer,
               !(await externalRenderer.isDaemonResponsive(
                   timeout: Self.externalRendererHealthCheckTimeout
               )) {
                AppLogger.error(.wallpaper, "唤醒时 video-renderer 探活失败，准备换代", metadata: [
                    "reason": reason
                ])
                guard await forceRecycleExternalRenderer(reason: "\(reason)-unresponsive") else {
                    scheduleExternalRendererRestart(afterExitStatus: -1)
                    return
                }
            }
        }

        let wasPaused = isPaused
        let pausedIDs = externalPausedScreenIDs
        let desiredScreenIDs = videoTargetScreenIDs
        let desiredFingerprints = videoTargetScreenFingerprints
        externalFirstFrameReadyScreenIDs.subtract(
            targets.map(\.wallpaperScreenIdentifier)
        )
        if clearExistingRendererState {
            // Keep owned + presented IDs so the following set can freeze the
            // last frame and host still treats this as a live video replacement.
            // Reconfigure itself is auto-committed by the helper when the fresh
            // pipeline produces a drawable.
            externalFirstFrameReadyScreenIDs.subtract(
                targets.map(\.wallpaperScreenIdentifier)
            )
        }
        var reboundIDs = Set<String>()
        var reboundFingerprints = Set<String>()
        let maximumAttempts = recoverUnresponsiveRenderer ? 2 : 1
        reconfigureAttempts: for attempt in 0..<maximumAttempts {
            let requestID = UUID().uuidString
            for screen in targets {
                let screenID = screen.wallpaperScreenIdentifier
                externalRequestIDByScreenID[screenID] = requestID
                guard let sourceURL = videoURL(for: screen) ?? currentVideoURL,
                      FileManager.default.fileExists(atPath: sourceURL.path),
                      let screenIndex = externalScreenIndex(for: screen) else {
                    continue
                }
                let playbackURL = frameInterpolatedPlaybackURLByScreen[screenID]
                    ?? resolvedExternalPlaybackURL(for: sourceURL, screen: screen)
                let schedulerConfig = WallpaperSchedulerService.shared.config
                    .resolvedDisplayConfig(for: screenID)
                let looping = !(schedulerConfig.isEnabled && schedulerConfig.isOnEndMode)
                let command = VideoRendererProcessController.Command.set(
                    screen: screenIndex,
                    screenID: screenID,
                    requestID: requestID,
                    path: playbackURL.path,
                    posterPath: posterURL(for: screen)?.isFileURL == true
                        ? posterURL(for: screen)?.path
                        : nil,
                    frame: screen.frame,
                    muted: isMuted,
                    volume: volume(for: screen),
                    looping: looping,
                    shared: usesSharedVideoDecoder,
                    forceNewPipeline: forceNewPipeline,
                    hdrMetadataEnabled: WaifuXPreferences.shared.object(
                        forKey: "hdr_enabled"
                    ) as? Bool ?? false,
                    // Reconfigure has no host-side transition commit. The
                    // helper preserves the old drawable itself and commits
                    // the replacement when the fresh pipeline has a frame.
                    deferredPresentation: false,
                    transitionDuration: 0,
                    globalPaused: wasPaused,
                    screenPaused: pausedIDs.contains(screenID),
                    globalDisplaySyncEnabled: WallpaperSchedulerService.shared
                        .isGlobalDisplaySyncEnabled,
                    rate: playbackRate(for: sourceURL)
                )
                let setCommandTimeout = recoverUnresponsiveRenderer
                    ? Self.externalRendererWakeSetCommandTimeout
                    : Self.externalRendererSetCommandTimeout
                var response = await externalRenderer.sendCommand(
                    command,
                    screen: screenIndex,
                    timeout: setCommandTimeout
                )
                if response?.hasPrefix("OK") != true,
                   response != "ERROR: stale display topology",
                   recoverUnresponsiveRenderer {
                    let responsive = await externalRenderer.isDaemonResponsive(
                        timeout: Self.externalRendererHealthCheckTimeout
                    )
                    if !responsive {
                        guard attempt + 1 < maximumAttempts,
                              await forceRecycleExternalRenderer(
                                  reason: "\(reason)-setUnresponsive"
                              ) else {
                            scheduleExternalRendererRestart(afterExitStatus: -1)
                            return
                        }
                        // Recycling drops every child-owned window, including
                        // screens already rebound in this attempt. Restart the
                        // complete target set instead of resuming mid-list.
                        reboundIDs.removeAll()
                        reboundFingerprints.removeAll()
                        continue reconfigureAttempts
                    }
                    // The set can race display enumeration or a just-finished
                    // decoder teardown. A healthy daemon gets one direct
                    // retry before the screen is marked failed.
                    response = await externalRenderer.sendCommand(
                        command,
                        screen: screenIndex,
                        timeout: setCommandTimeout
                    )
                }
                guard response?.hasPrefix("OK") == true else {
                    AppLogger.error(.wallpaper, "外部视频显示器重连 set 失败", metadata: [
                        "screenID": screenID,
                        "reason": reason,
                        "response": response ?? "nil"
                    ])
                    continue
                }

                reboundIDs.insert(screenID)
                reboundFingerprints.insert(screen.wallpaperScreenFingerprint)
                rememberExternalOwnedScreen(screen)
                syncExternalPosterPath(
                    for: screen,
                    posterURL: posterURL(for: screen)
                )
                if wasPaused || pausedIDs.contains(screenID) {
                    showPosterImage(for: screenID)
                }
                if !externalLiveVideoScreenIDs.contains(screenID) {
                    applyCropToScreen(screen)
                }
                scheduleVideoLetterboxAnalysis(screenID: screenID, videoURL: playbackURL)
                prepareExternalFrameInterpolation(
                    screenID: screenID,
                    screen: screen,
                    videoURL: sourceURL
                )
            }
            break
        }

        // Keep matching child-owned windows alive while displays reconfigure.
        // A global stop tears every desktop-level window down before the new
        // pipelines can present a frame, which is the source of the visible
        // black desktop during monitor wake/rearrange. The child reuses each
        // matching stable screenID and only removes states for displays that
        // are no longer part of this live target set.
        let pruneIDs = Set(
            targets.flatMap {
                [$0.wallpaperScreenIdentifier, $0.wallpaperScreenFingerprint]
            }
        )
        externalRenderer.sendCommandFireAndForget(
            .pruneInactiveScreens(screenIDs: Array(pruneIDs))
        )

        let liveScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        videoTargetScreenIDs = desiredScreenIDs.intersection(liveScreenIDs)
            .union(reboundIDs)
        videoTargetScreenFingerprints = desiredFingerprints.union(reboundFingerprints)
        externalPausedScreenIDs = pausedIDs.intersection(videoTargetScreenIDs)
        if wasPaused {
            externalRenderer.sendCommandFireAndForget(.pause(screen: nil))
        }
        let grainIntensity = ArcBackgroundSettings.shared.grainTextureEnabled
            ? ArcBackgroundSettings.shared.grainIntensity
            : 0
        externalRenderer.sendCommandFireAndForget(
            .setGrainOverlay(screen: nil, intensity: grainIntensity)
        )
        lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
        persistState()
        if #available(macOS 26.0, *) {
            LockScreenWallpaperService.shared.syncInstanceCatalogToSocketServer()
            syncAllDisplayVideosToExtension()
        }
    }

    /// Player/AVPlayerLooper 的创建在高分辨率外接盘和多屏共享模式下可能
    /// 阻塞 renderer 主线程数秒；set 只等待窗口/player 建立，不等待首帧。
    private static let externalRendererSetCommandTimeout: TimeInterval = 30
    /// 唤醒恢复不允许被一个失效的 AVFoundation 管线拖住。健康 renderer 的
    /// `set` 通常几十毫秒返回；超过 3 秒直接探活并换代，比等待通用 30 秒可靠。
    private static let externalRendererWakeSetCommandTimeout: TimeInterval = 3
    /// 播放控制类命令（pause/resume/poster）的超时。
    /// 健康 daemon 毫秒级响应；楔死时必须快速失败让上层触发换代自愈，
    /// 不能让一次点击串行阻塞 15-30s（旧值 15s 曾让菜单暂停"点了没反应"）。
    private static let externalRendererPlaybackControlTimeout: TimeInterval = 2.5
    /// 唤醒探活只发送 ping，不应被解码/窗口初始化拖到 2.5s 以上。
    private static let externalRendererHealthCheckTimeout: TimeInterval = 1.5
    private func resetExternalWakeRecoveryTracking(suspended: Bool) {
        externalWakeRecoveryGeneration &+= 1
        externalWakeRecoveryTask?.cancel()
        externalWakeRecoveryTask = nil
        externalWakeNeedsDisplayReconfigure = false
        externalWakeNeedsPipelineRecovery = false
        externalPlaybackSuspendedAt = suspended ? Date() : nil
    }

    private func markExternalRendererSuspended() {
        guard externalRenderingActive, externalPlaybackSuspendedAt == nil else {
            return
        }
        externalPlaybackSuspendedAt = Date()
        // A healthy renderer process can still hold an invalid AVPlayer /
        // VideoToolbox session after clamshell sleep. Treat every sleep as a
        // pipeline boundary; a later play/seek is not a reliable recovery.
        externalWakeNeedsPipelineRecovery = true
    }

    /// Refreshes the helper's shared lock state.
    /// - Returns: true when the helper was recycled and needs a full rebind.
    @discardableResult
    private func refreshExternalRendererPlaybackState(reason: String) async -> Bool {
        guard externalRenderingActive else { return false }
        guard externalRenderer.isRunning else {
            AppLogger.error(.wallpaper, "外部视频唤醒时 renderer 已退出", metadata: [
                "reason": reason
            ])
            if await externalRenderer.startDaemon() {
                return true
            }
            scheduleExternalRendererRestart(afterExitStatus: -1)
            return false
        }
        guard await externalRenderer.isDaemonResponsive(
            timeout: Self.externalRendererHealthCheckTimeout
        ) else {
            AppLogger.error(.wallpaper, "外部视频唤醒探活失败，回收 renderer", metadata: [
                "reason": reason
            ])
            if await forceRecycleExternalRenderer(reason: "\(reason)-unresponsive") {
                AppLogger.info(.wallpaper, "外部视频 renderer 已换代，等待唤醒重配置", metadata: [
                    "reason": reason
                ])
                return true
            } else {
                scheduleExternalRendererRestart(afterExitStatus: -1)
            }
            return false
        }
        let response = await externalRenderer.sendCommand(
            .refreshPlaybackState,
            screen: nil,
            timeout: Self.externalRendererPlaybackControlTimeout
        )
        guard response?.hasPrefix("OK") == true else {
            AppLogger.error(.wallpaper, "外部视频唤醒状态刷新失败", metadata: [
                "reason": reason,
                "response": response ?? "nil"
            ])
            return false
        }
        AppLogger.debug(.wallpaper, "外部视频唤醒状态已刷新", metadata: [
            "reason": reason
        ])
        return false
    }

    private func scheduleExternalRendererWakeRecovery(
        reason: String,
        reconfigureDisplays: Bool
    ) {
        guard externalRenderingActive else { return }
        externalWakeNeedsDisplayReconfigure =
            externalWakeNeedsDisplayReconfigure || reconfigureDisplays
        // `screensDidWake`/`didWake` can arrive without a matching sleep
        // notification on a notebook lid cycle. The display wake itself is
        // enough evidence that the old decoder must not be reused.
        if reconfigureDisplays {
            externalWakeNeedsPipelineRecovery = true
        }
        if let suspendedAt = externalPlaybackSuspendedAt {
            let suspendedDuration = Date().timeIntervalSince(suspendedAt)
            externalPlaybackSuspendedAt = nil
            externalWakeNeedsPipelineRecovery = true
            AppLogger.info(.wallpaper, "锁屏/睡眠后启用视频解码管线重建", metadata: [
                "reason": reason,
                "duration": String(format: "%.1f", suspendedDuration)
            ])
        }
        externalWakeRecoveryGeneration &+= 1
        let generation = externalWakeRecoveryGeneration
        externalWakeRecoveryTask?.cancel()
        externalWakeRecoveryTask = Task { @MainActor [weak self] in
            var didRebuildPipeline = false
            let delays: [UInt64] = [
                0,
                350_000_000,
                900_000_000,
                1_500_000_000,
                3_000_000_000
            ]
            for (pass, delay) in delays.enumerated() {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard !Task.isCancelled,
                      let self,
                      self.externalWakeRecoveryGeneration == generation,
                      self.externalRenderingActive else {
                    return
                }
                if pass == 2,
                   !didRebuildPipeline,
                   (
                       self.externalWakeNeedsDisplayReconfigure
                        || self.externalWakeNeedsPipelineRecovery
                   ) {
                    let forceNewPipeline = self.externalWakeNeedsPipelineRecovery
                    await self.reconfigureExternalRendererForCurrentScreens(
                        reason: "\(reason)-pipelineRecovery",
                        forceNewPipeline: forceNewPipeline,
                        recoverUnresponsiveRenderer: true
                    )
                    guard self.externalWakeRecoveryGeneration == generation else {
                        return
                    }
                    self.externalWakeNeedsDisplayReconfigure = false
                    self.externalWakeNeedsPipelineRecovery = false
                    didRebuildPipeline = true
                } else if (pass == 3 || pass == 4),
                          self.currentTargetScreenConfigurations()
                            != self.lastAppliedScreenConfigurations {
                    // External displays can be enumerated a few seconds after
                    // wake. Only rebind again when the target topology really
                    // changed; do not cancel a healthy replacement pipeline.
                    await self.reconfigureExternalRendererForCurrentScreens(
                        reason: "\(reason)-lateDisplayRecovery",
                        recoverUnresponsiveRenderer: true
                    )
                    didRebuildPipeline = true
                } else {
                    let didRecycle = await self.withExternalRendererTransaction {
                        guard self.externalWakeRecoveryGeneration == generation,
                              self.externalRenderingActive else {
                            return false
                        }
                        return await self.refreshExternalRendererPlaybackState(
                            reason: "\(reason)-pass\(pass)"
                        )
                    }
                    if didRecycle,
                       self.externalWakeRecoveryGeneration == generation,
                       self.externalRenderingActive {
                        await self.reconfigureExternalRendererForCurrentScreens(
                            reason: "\(reason)-rebindAfterRecycle",
                            forceNewPipeline: true,
                            recoverUnresponsiveRenderer: true
                        )
                        guard self.externalWakeRecoveryGeneration == generation else {
                            return
                        }
                        self.externalWakeNeedsDisplayReconfigure = false
                        self.externalWakeNeedsPipelineRecovery = false
                        didRebuildPipeline = true
                    }
                }
            }
            if self?.externalWakeRecoveryGeneration == generation {
                self?.externalWakeRecoveryTask = nil
            }
        }
    }

    /// 外部视频事务门最长持有时间。允许多屏 set 串行初始化后再进入
    /// 首帧等待，避免 watchdog 在正常的高分辨率重建期间释放事务门。
    private static let externalRendererTransactionWatchdog: TimeInterval = 90

    private func withExternalRendererTransaction<T>(
        _ operation: () async throws -> T
    ) async rethrows -> T {
        await acquireExternalRendererTransaction()
        externalRendererTransactionEpoch &+= 1
        let epoch = externalRendererTransactionEpoch

        // 保险丝：持有者 90s 未完成时强制释放事务门。实测曾出现持有者卡死
        // 13 分钟、所有后续视频切换静默排队（scene 切换不受影响）的故障，
        // 这里保证最坏 90s 内自愈；epoch 防止卡死持有者晚到的 defer 误放
        // 新事务的门。
        let watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(Self.externalRendererTransactionWatchdog * 1_000_000_000)
            )
            guard let self,
                  self.externalRendererTransactionEpoch == epoch,
                  self.externalRendererTransactionActive else {
                return
            }
            AppLogger.error(
                .wallpaper,
                "外部视频渲染事务超过 \(Int(Self.externalRendererTransactionWatchdog))s 未完成，强制释放事务门"
            )
            self.externalTransitionGeneration &+= 1
            let pendingRequestIDs = Set(self.externalRequestIDByScreenID.values)
            for requestID in pendingRequestIDs {
                self.externalRenderer.sendCommandFireAndForget(
                    .cancelTransition(requestID: requestID)
                )
            }
            self.externalPendingCommitScreenIDs.removeAll()
            self.externalRendererTransactionEpoch &+= 1
            self.releaseExternalRendererTransaction()
        }
        defer {
            watchdog.cancel()
            if externalRendererTransactionEpoch == epoch {
                releaseExternalRendererTransaction()
            }
        }
        return try await operation()
    }

    private func acquireExternalRendererTransaction() async {
        let waitStart = Date()
        var loggedWait = false
        while externalRendererTransactionActive {
            if !loggedWait, Date().timeIntervalSince(waitStart) > 3.0 {
                loggedWait = true
                AppLogger.error(.wallpaper, "等待外部视频事务门释放超过 3s")
            }
            await withCheckedContinuation { continuation in
                externalRendererTransactionWaiters.append(continuation)
            }
        }
        externalRendererTransactionActive = true
    }

    private func releaseExternalRendererTransaction() {
        externalRendererTransactionActive = false
        guard !externalRendererTransactionWaiters.isEmpty else { return }
        externalRendererTransactionWaiters.removeFirst().resume()
    }

    private func scheduleDelayedExternalRendererReconfigure(reason: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self,
                  self.externalRenderingActive,
                  self.hasActiveVideoWallpaper else {
                return
            }
            Task { @MainActor [weak self] in
                await self?.reconfigureExternalRendererForCurrentScreens(reason: reason)
            }
        }
    }

    @discardableResult
    private func synchronizeExistingWindowFramesToCurrentScreens() -> Bool {
        let targetScreens = screensForVideoWallpaperTargets()
        var didAdjustAnyWindow = false

        for screen in targetScreens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let window = windows[screenID] else { continue }
            if synchronizeWindow(window, to: screen) {
                didAdjustAnyWindow = true
            }
        }

        let targetScreenIDs = Set(targetScreens.map(\.wallpaperScreenIdentifier))
        if !targetScreenIDs.isEmpty, Set(windows.keys) == targetScreenIDs {
            lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
        }

        return didAdjustAnyWindow
    }

    @discardableResult
    private func synchronizeWindow(_ window: WallpaperVideoWindow, to screen: NSScreen) -> Bool {
        let targetFrame = screen.frame
        var didAdjust = false

        if rectsDiffer(window.frame, targetFrame) {
            window.setFrame(targetFrame, display: true)
            didAdjust = true
        }

        if let containerView = window.contentView as? WallpaperVideoContainerView {
            let targetContentFrame = NSRect(origin: .zero, size: targetFrame.size)
            if rectsDiffer(containerView.frame, targetContentFrame) {
                containerView.frame = targetContentFrame
                containerView.setFrameSize(targetFrame.size)
                didAdjust = true
            }
            containerView.needsLayout = true
            containerView.layoutSubtreeIfNeeded()
        }

        return didAdjust
    }

    private func rectsDiffer(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        let tolerance: CGFloat = 0.5
        return abs(lhs.origin.x - rhs.origin.x) > tolerance ||
        abs(lhs.origin.y - rhs.origin.y) > tolerance ||
        abs(lhs.size.width - rhs.size.width) > tolerance ||
        abs(lhs.size.height - rhs.size.height) > tolerance
    }

    private func rebuildWindows(targetScreen: NSScreen? = nil, animatedTransition: Bool = false) throws {
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }
        guard hasActiveVideoWallpaper else { return }
        capturePlaybackPositions()
        if let targetScreen {
            let targetID = targetScreen.wallpaperScreenIdentifier
            if let player = players[targetID] {
                cancelSavedPlaybackPositionRestore(for: player)
                // 本屏还有同文件的共享 owner 时，不能把那次恢复的进度删掉；
                // 只有最后一个引用者离开才让后续启动使用最后的有效采样。
                if screenIDsReferencingPlayer(player).filter({ $0 != targetID }).isEmpty {
                    if let path = anchoredVideoPath(for: player) {
                        resumePositions.removeValue(forKey: path)
                    }
                }
            }
        } else {
            cancelSavedPlaybackPositionRestore()
        }

        // 如果正在重建，跳过此次请求
        // 注意：@MainActor 保证串行执行，无需额外加锁
        guard !isRebuilding else {
            NSLog("[VideoWallpaperManager] Rebuild already in progress, skipping...")
            return
        }

        isRebuilding = true
        defer { isRebuilding = false }

        // 如果指定了目标屏幕，只重建该屏幕的窗口
        let screensToRebuild: [NSScreen]
        if let targetScreen = targetScreen {
            let targetScreenID = targetScreen.wallpaperScreenIdentifier
            let targetFingerprint = targetScreen.wallpaperScreenFingerprint
            guard NSScreen.screens.contains(where: { screen in
                screen.wallpaperScreenIdentifier == targetScreenID ||
                screen.wallpaperScreenFingerprint == targetFingerprint
            }) else {
                AppLogger.error(.wallpaper, "Video rebuild skipped because target screen disconnected", metadata: [
                    "targetScreenID": targetScreenID,
                    "targetFingerprint": targetFingerprint,
                    "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
                ])
                NSLog("[VideoWallpaperManager] Skipped rebuild because target screen is disconnected: \(targetScreenID)")
                return
            }
            screensToRebuild = [targetScreen]
            // 保留其他屏幕的窗口
            for (screenID, _) in windows {
                if screenID != targetScreenID {
                    // 保留非目标窗口，稍后重新添加
                    // 注意：这里我们简单地保留所有窗口，只更新目标屏幕
                }
            }
        } else {
            screensToRebuild = screensForVideoWallpaperTargets()
        }

        NSLog("[VideoWallpaperManager] Rebuilding windows for \(screensToRebuild.count) screen(s)")

        // 全局同源视频切换不能 teardown：旧共享解码必须一直播放到新共享解码首帧就绪。
        if targetScreen == nil {
            // 单显示器的“全局切换”不会开启 shared decoder，但同样必须保留旧
            // player 到新视频 preroll 完成。此前这里强制要求 shared=true，导致
            // 单屏全局路径先 teardown 旧窗口，慢视频的整个加载期都暴露纯黑。
            let canStageGlobalTransition = animatedTransition
                && (usesSharedVideoDecoder || screensToRebuild.count == 1)
                && !windows.isEmpty
                && screensToRebuild.allSatisfy {
                    presentedVideoScreenIDs.contains($0.wallpaperScreenIdentifier)
                }
                && screensToRebuild.allSatisfy { windows[$0.wallpaperScreenIdentifier]?.contentView is WallpaperVideoContainerView }

            if canStageGlobalTransition,
               stageGlobalSharedVideoTransition(for: screensToRebuild) {
                NSLog("[VideoWallpaperManager] Staged global shared-player transition for \(screensToRebuild.count) screen(s)")
            } else {
                // Scene/Web -> 全屏视频没有旧的本机视频窗口，不能走 shared-player
                // staging；但 teardownAllWindows 会清理跨类型标记。先保存目标屏标记，
                // 否则后面 createWindow 会按普通视频路径提前 reveal，旧 Scene 也不会
                // 在首帧就绪后退出。
                let rebuildingScreenIDs = Set(screensToRebuild.map(\.wallpaperScreenIdentifier))
                let crossTypeScreenIDs = pendingCrossTypeVideoScreenIDs.intersection(rebuildingScreenIDs)
                let requestedSharedDecoder = usesSharedVideoDecoder
                globalTransitionSourceRollback = nil
                cancelPendingGlobalVideoTransition(reason: "globalImmediateRebuild")
                teardownAllWindows()
                pendingCrossTypeVideoScreenIDs.formUnion(crossTypeScreenIDs)
                // teardown 只是在释放旧窗口，不应改写本次 apply 已决定的解码模式。
                usesSharedVideoDecoder = requestedSharedDecoder
                for screen in screensToRebuild {
                    do {
                        guard let videoURL = self.videoURL(for: screen) else { continue }
                        try createWindow(for: screen, videoURL: videoURL, muted: isMuted)
                    } catch {
                        NSLog("[VideoWallpaperManager] Failed to create window: \(error.localizedDescription)")
                    }
                }
            }
        } else {
            guard let targetScreen = targetScreen else { return }
            // A committed global crossfade still owns cancellation hooks after
            // its pending player was promoted. Cancel it before assigning this
            // screen's next player, so its owner reconciliation cannot replace
            // or retire the newly created pipeline.
            if pendingGlobalTransitionPlayer != nil || globalTransitionResourceCleanup != nil {
                cancelPendingGlobalVideoTransition(reason: "supersededBySingleScreenRebuild")
            }
            let targetScreenID = targetScreen.wallpaperScreenIdentifier
            // 优先按 screenID 命中；失败时再按窗口 frame 匹配，防止 screenID 短暂变化时
            // 副屏误走 createWindow（alpha=0）路径，看起来像软件壁纸退出。
            let resolvedWindowEntry = existingVideoWindowEntry(for: targetScreen)
            if let resolvedWindowEntry,
               let containerView = resolvedWindowEntry.window.contentView as? WallpaperVideoContainerView {
                if resolvedWindowEntry.screenID != targetScreenID {
                    rekeyVideoWindowState(from: resolvedWindowEntry.screenID, to: targetScreenID)
                }
                let existingWindow = resolvedWindowEntry.window
                synchronizeWindow(existingWindow, to: targetScreen)
                // 复用窗口：尽量保留旧层直到新层首帧就绪，避免自动切换时硬闪。
                let mappedPlayer = players[targetScreenID]
                // A previous request may still be warming its incoming player.
                // Preserve the player actually visible in the main layer when
                // that request is superseded, rather than its incoming mapping.
                let oldPlayer = (containerView.playerLayer.player as? AVQueuePlayer) ?? mappedPlayer
                let oldLooper = oldPlayer === mappedPlayer
                    ? loopers[targetScreenID]
                    : oldPlayer.flatMap { playerLeakAuditEntries[ObjectIdentifier($0)]?.looper }

                // 1. 创建新 player（同文件可机会式复用其它屏的解码管线）
                guard let videoURL = videoURL(for: targetScreen) else {
                    NSLog("[VideoWallpaperManager] Missing video URL for target screen \(targetScreenID)")
                    return
                }

                // 检查该屏幕是否使用"播完即换"模式
                let schedulerConfig = WallpaperSchedulerService.shared.config.resolvedDisplayConfig(for: targetScreenID)
                let isOnEndMode = schedulerConfig.isEnabled && schedulerConfig.isOnEndMode

                let playbackURL = videoURL
                // 先从 map 摘掉旧引用，再 resolve，避免本屏旧 player 被当成可复用源。
                players.removeValue(forKey: targetScreenID)
                loopers.removeValue(forKey: targetScreenID)
                let components = resolvePlayerComponents(
                    for: targetScreen,
                    videoURL: playbackURL,
                    muted: isMuted,
                    enableLooping: !isOnEndMode
                )
                assignPlayerComponents(components, to: targetScreenID)

                // 更新噪点纹理叠加（桌面壁纸颗粒蒙层，由 Settings 开关独立控制）
                let grainEnabled = ArcBackgroundSettings.shared.grainTextureEnabled
                if grainEnabled {
                    containerView.showGrainOverlay(intensity: ArcBackgroundSettings.shared.grainIntensity)
                } else {
                    containerView.hideGrainOverlay()
                }

                // 异步切换期间让旧 player 继续可见；不能提前盖 poster 或停旧解码。
                let shouldAnimateReplacement = animatedTransition && oldPlayer != nil && oldPlayer !== components.player
                invalidatePosterDisplay(for: targetScreenID)
                let retentionToken: UUID? = {
                    guard shouldAnimateReplacement, let oldPlayer else { return nil }
                    return retainPlayerDuringTransition(oldPlayer, for: targetScreenID)
                }()
                let readinessToken = UUID()

                // 换片不重建窗口，必须自行加载新视频尺寸：沿用旧视频的 videoSizes
                // 会让 fill/fit crop 按错误比例拉伸新画面（16:9 → 超宽片被纵向
                // 拉长 ~33%）。动画路径以 readinessToken 守卫；立即替换路径以
                // player/window 归属守卫，被顶替的请求不得再提交布局。
                let replacementWindow = existingWindow
                if animatedTransition {
                    refreshVideoSizeForReplacement(screenID: targetScreenID, videoURL: playbackURL) { [weak self] in
                        self?.playerItemObserverTokens[targetScreenID] == readinessToken
                    }
                } else {
                    refreshVideoSizeForReplacement(screenID: targetScreenID, videoURL: playbackURL) { [weak self] in
                        self?.players[targetScreenID] === components.player
                            && self?.windows[targetScreenID] === replacementWindow
                    }
                }

                let cancelReplacement: @MainActor @Sendable () -> Void = { [weak self] in
                    guard let self else { return }
                    // A newer replacement installs its token before canceling
                    // this hook. Only invalidate this request's readiness work.
                    if self.playerItemObserverTokens[targetScreenID] == readinessToken {
                        self.playerItemObservers.removeValue(forKey: targetScreenID)?.invalidate()
                        self.playerItemObserverTokens.removeValue(forKey: targetScreenID)
                        self.fadeInTimeouts.removeValue(forKey: targetScreenID)?.cancel()
                    }
                    if let oldPlayer, oldPlayer !== components.player, let retentionToken {
                        self.endPlayerTransitionRetention(
                            oldPlayer, for: targetScreenID, matching: retentionToken
                        )
                        self.releasePlayerIfUnreferenced(oldPlayer, looper: oldLooper)
                    }
                    self.releasePlayerIfUnreferenced(components.player, looper: components.looper)
                }
                let finalizeReplacement: @MainActor @Sendable () -> Void = { [weak self, weak containerView, weak existingWindow] in
                    guard let self else { return }
                    guard let containerView, let existingWindow,
                          self.players[targetScreenID] === components.player,
                          self.windows[targetScreenID] === existingWindow,
                          existingWindow.contentView === containerView else {
                        // A newer apply may have discarded this transition. Only
                        // release resources owned by this request; do not commit
                        // its stale player, rollback, or playback observer.
                        cancelReplacement()
                        return
                    }
                    self.screenTransitionSourceRollbacks.removeValue(forKey: targetScreenID)
                    // crossfade 完成时已把 player 写进主层；这里再写一次保持非动画路径一致。
                    containerView.playerLayer.videoGravity = .resize
                    containerView.attachPlayer(components.player)
                    self.hidePosterImage(for: targetScreenID)
                    self.applyCropToScreen(targetScreen)
                    self.scheduleVideoLetterboxAnalysis(screenID: targetScreenID, videoURL: videoURL)
                    self.prepareFrameInterpolation(
                        screenID: targetScreenID,
                        screen: targetScreen,
                        videoURL: videoURL,
                        player: components.player,
                        item: components.item,
                        containerView: containerView
                    )
                    self.presentedVideoScreenIDs.insert(targetScreenID)

                    // 仅当旧 player 不再被任何屏引用时才停解/清队列（共享解码时另一屏可能仍在用）。
                    if let oldPlayer, oldPlayer !== components.player {
                        self.endPlayerTransitionRetention(oldPlayer, for: targetScreenID, matching: retentionToken)
                        self.releasePlayerIfUnreferenced(oldPlayer, looper: oldLooper)
                    }

                    if isOnEndMode {
                        self.onEndModeScreens.insert(targetScreenID)
                        self.setupPlaybackEndObserver(for: targetScreenID, player: components.player, item: components.item)
                    } else {
                        self.onEndModeScreens.remove(targetScreenID)
                        if let observer = self.playbackEndObservers[targetScreenID] {
                            NotificationCenter.default.removeObserver(observer)
                            self.playbackEndObservers.removeValue(forKey: targetScreenID)
                        }
                    }
                    // 如果目标屏原先持有旧共享管线唯一的 end observer，切走后把
                    // observer 迁给仍引用旧文件的屏幕，不能让旧管线失去播完事件。
                    if let oldPlayer, oldPlayer !== components.player {
                        self.rehomePlaybackEndObserverIfNeeded(for: oldPlayer, preferredScreenID: nil)
                    }
                }

                if shouldAnimateReplacement {
                    playerItemObservers[targetScreenID]?.invalidate()
                    playerItemObservers.removeValue(forKey: targetScreenID)
                    playerItemObserverTokens.removeValue(forKey: targetScreenID)
                    fadeInTimeouts[targetScreenID]?.cancel()
                    fadeInTimeouts.removeValue(forKey: targetScreenID)

                    playerItemObserverTokens[targetScreenID] = readinessToken
                    let incomingLayer = containerView.preparePlayerForCrossfade(
                        components.player,
                        onCancel: cancelReplacement
                    )

                    // Hidden warm-up layer must be attached before decoding. Do not
                    // start playback yet: first preroll the Looper's real queue item,
                    // then start it immediately before the crossfade.
                    // 提前 play 会让慢视频在切换前抢占主层输出，表现为半截空窗。
                    let screenVolume = volumeByScreen[targetScreenID] ?? volume
                    applyPlayerAudioPolicy(components.player, muted: isMuted, volume: screenVolume)

                    let beginAnimatedSwap: @MainActor @Sendable (String) -> Void = { [weak self, weak containerView, weak existingWindow, weak incomingLayer] reason in
                        guard let self else { return }
                        guard self.playerItemObserverTokens[targetScreenID] == readinessToken else { return }
                        guard let containerView, let existingWindow, let incomingLayer,
                              self.players[targetScreenID] === components.player,
                              self.windows[targetScreenID] === existingWindow,
                              existingWindow.contentView === containerView,
                              incomingLayer.player === components.player else {
                            cancelReplacement()
                            return
                        }
                        self.playerItemObservers[targetScreenID]?.invalidate()
                        self.playerItemObservers.removeValue(forKey: targetScreenID)
                        self.playerItemObserverTokens.removeValue(forKey: targetScreenID)
                        self.fadeInTimeouts[targetScreenID]?.cancel()
                        self.fadeInTimeouts.removeValue(forKey: targetScreenID)

                        // AVPlayerLooper 可能在预热期间插入新的循环 item，交接前再应用一次音频策略。
                        let screenVolume = self.volumeByScreen[targetScreenID] ?? self.volume
                        self.applyPlayerAudioPolicy(components.player, muted: self.isMuted, volume: screenVolume)
                        if self.shouldPlayNativeVideo(for: targetScreenID) {
                            self.playWallpaperPlayer(
                                components.player,
                                screenID: targetScreenID
                            )
                        }

                        // 揭开前按新视频真实尺寸重排：隐藏预热层与旧层/冻帧一起
                        // 切到新几何，crossfade 第一帧就是正确比例；晚到的尺寸由
                        // refreshVideoSizeForReplacement 的兜底重排修正。
                        if let currentScreen = NSScreen.screens.first(where: {
                            $0.wallpaperScreenIdentifier == targetScreenID
                        }) {
                            self.applyCropToScreen(currentScreen)
                        }

                        containerView.crossfadePreparedPlayer(
                            components.player,
                            duration: self.automaticSwitchTransitionDuration
                        ) { [weak self, weak existingWindow, weak containerView] in
                            finalizeReplacement()
                            guard let self, let existingWindow, let containerView,
                                  self.players[targetScreenID] === components.player,
                                  self.windows[targetScreenID] === existingWindow,
                                  existingWindow.contentView === containerView else { return }
                            if let window = self.windows[targetScreenID] {
                                Self.revealDesktopWallpaperWindow(window)
                            }
                            self.scheduleDisplaySwitchStableRelease(screenID: targetScreenID, reason: reason)
                        }
                    }

                    let observer = incomingLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
                        guard change.newValue == true else { return }
                        DispatchQueue.main.async {
                            beginAnimatedSwap("replacementReady")
                        }
                    }
                    playerItemObservers[targetScreenID] = observer

                    // AVPlayerLooper 的 template item 可能一直是 unknown；应等待其
                    // currentItem 副本 ready 后 preroll。该条件不依赖隐藏 layer 是否
                    // 被 WindowServer 合成，慢视频只会让旧壁纸多显示一会，不会提前暴露新层。
                    Task { @MainActor [weak self, weak player = components.player, weak containerView] in
                        guard let self, let player, containerView != nil else { return }
                        let deadline = Date().addingTimeInterval(30)
                        while Date() < deadline {
                            guard self.playerItemObserverTokens[targetScreenID] == readinessToken else { return }
                            if let currentItem = player.currentItem {
                                if currentItem.status == .failed { return }
                                if currentItem.status == .readyToPlay {
                                    guard !self.nativePlaybackInterrupted else { return }
                                    self.applyPlayerAudioPolicy(player, muted: self.isMuted, volume: screenVolume)
                                    player.preroll(
                                        atRate: Float(self.playbackRate(forScreenID: targetScreenID))
                                    ) { success in
                                        guard success else { return }
                                        Task { @MainActor in
                                            beginAnimatedSwap("replacementPrerolled")
                                        }
                                    }
                                    return
                                }
                            }
                            try? await Task.sleep(nanoseconds: 25_000_000)
                        }
                    }

                    let timeout = DispatchWorkItem { [weak self, weak containerView] in
                        guard let self, let containerView,
                              self.playerItemObserverTokens[targetScreenID] == readinessToken else { return }
                        self.playerItemObservers[targetScreenID]?.invalidate()
                        self.playerItemObservers.removeValue(forKey: targetScreenID)
                        self.playerItemObserverTokens.removeValue(forKey: targetScreenID)
                        self.fadeInTimeouts.removeValue(forKey: targetScreenID)
                        if let oldPlayer {
                            // Restore ownership before the cancellation hook
                            // releases this request's resources. The visible
                            // fallback player must remain alive on timeout.
                            self.players[targetScreenID] = oldPlayer
                            self.loopers.removeValue(forKey: targetScreenID)
                            if let oldLooper {
                                self.loopers[targetScreenID] = oldLooper
                            }
                            self.endPlayerTransitionRetention(oldPlayer, for: targetScreenID, matching: retentionToken)
                        }
                        containerView.discardPreparedPlayerTransition()
                        if let rollback = self.screenTransitionSourceRollbacks.removeValue(forKey: targetScreenID) {
                            self.videoURLByScreen[targetScreenID] = rollback.videoURL
                            self.videoURLByScreenFingerprint[rollback.fingerprint] = rollback.videoURL
                            self.posterURLByScreen[targetScreenID] = rollback.posterURL
                            self.posterURLByScreenFingerprint[rollback.fingerprint] = rollback.posterURL
                            // 预热期可能已按新视频尺寸重排；回滚保留旧视频时
                            // 必须恢复旧视频的真实尺寸，否则旧画面反过来被拉伸。
                            self.videoSizes.removeValue(forKey: targetScreenID)
                            if let currentScreen = NSScreen.screens.first(where: {
                                $0.wallpaperScreenIdentifier == targetScreenID
                            }) {
                                self.applyCropToScreen(currentScreen)
                            }
                            self.refreshVideoSizeForReplacement(
                                screenID: targetScreenID,
                                videoURL: rollback.videoURL
                            ) { [weak self, weak oldPlayer] in
                                guard let self, let oldPlayer else { return false }
                                return self.players[targetScreenID] === oldPlayer
                            }
                            self.syncCurrentVideoURL()
                            self.persistState()
                        }
                        NSLog("[VideoWallpaperManager] Replacement first-frame timeout on \(targetScreenID); old video kept playing")
                        self.scheduleDisplaySwitchStableRelease(screenID: targetScreenID, reason: "replacementFirstFrameTimeout")
                    }
                    fadeInTimeouts[targetScreenID] = timeout
                    // 与 createWindow 跨类型预热上限对齐；慢视频宁可多显示旧画面也不提前揭黑。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: timeout)
                } else {
                    screenTransitionSourceRollbacks.removeValue(forKey: targetScreenID)
                    containerView.cancelPlayerTransitionIfNeeded()
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    containerView.playerLayer.videoGravity = .resize
                    containerView.attachPlayer(components.player)
                    CATransaction.commit()
                    applyCropToScreen(targetScreen)
                    // 非动画替换会立即播放，新播放器绑定到 layer 后先同步静音音频轨状态。
                    let screenVolume = volumeByScreen[targetScreenID] ?? volume
                    applyPlayerAudioPolicy(components.player, muted: isMuted, volume: screenVolume)
                    if shouldPlayNativeVideo(for: targetScreenID) {
                        playWallpaperPlayer(
                            components.player,
                            screenID: targetScreenID
                        )
                    }
                    finalizeReplacement()
                    Self.revealDesktopWallpaperWindow(existingWindow)
                    scheduleDisplaySwitchStableRelease(screenID: targetScreenID, reason: "replacementImmediate")
                }

                NSLog("[VideoWallpaperManager] Replaced player for screen \(targetScreenID) with animated=\(shouldAnimateReplacement)")
            } else {
                // 没有现有窗口，创建新窗口
                do {
                    guard let videoURL = videoURL(for: targetScreen) else {
                        NSLog("[VideoWallpaperManager] Missing video URL for target screen \(targetScreenID)")
                        return
                    }
                    try createWindow(for: targetScreen, videoURL: videoURL, muted: isMuted)
                } catch {
                    NSLog("[VideoWallpaperManager] Failed to create window: \(error.localizedDescription)")
                }
            }
        }

        lastAppliedScreenConfigurations = currentTargetScreenConfigurations()
        NSLog("[VideoWallpaperManager] Windows rebuilt successfully")
    }

    /// Build exactly one incoming AVQueuePlayer for a global same-video apply.
    /// Existing windows/layers and their old player remain untouched until every
    /// hidden incoming layer reports a decoded frame ready for display.
    @discardableResult
    /// 全局同源视频切换：先只预热 leader 屏的新 shared player，确认时间轴推进后再
    /// 串行挂 follower 预热层，全部 ready 后才统一 black commit。
    /// 避免多屏同时 attach 未起播的 AVQueuePlayer 导致部分层永远 isReadyForDisplay=false。
    private func stageGlobalSharedVideoTransition(for screens: [NSScreen]) -> Bool {
        guard !isTerminating else { return false }
        guard let firstScreen = screens.first,
              let videoURL = videoURL(for: firstScreen) else { return false }
        let expectedPath = videoURL.standardizedFileURL.path
        guard screens.allSatisfy({ self.videoURL(for: $0)?.standardizedFileURL.path == expectedPath }) else {
            return false
        }

        var containersByScreen: [String: WallpaperVideoContainerView] = [:]
        var oldPlayersByScreen: [String: AVQueuePlayer] = [:]
        var oldLoopersByScreen: [String: AVPlayerLooper] = [:]
        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let window = windows[screenID],
                  let container = window.contentView as? WallpaperVideoContainerView,
                  let visiblePlayer = (container.playerLayer.player as? AVQueuePlayer) ?? players[screenID] else {
                return false
            }
            synchronizeWindow(window, to: screen)
            containersByScreen[screenID] = container
            oldPlayersByScreen[screenID] = visiblePlayer
            if let looper = playerLooper(for: visiblePlayer, preferredScreenID: screenID) {
                oldLoopersByScreen[screenID] = looper
            }
        }
        guard !oldPlayersByScreen.isEmpty else { return false }

        // A previous global commit may have promoted only some displays. Keep
        // each display's actual main-layer player, including a P/A mixture, and
        // acquire new tokens before canceling the previous request's owners.
        let retentionTokens = oldPlayersByScreen.mapValues { _ in UUID() }
        for (screenID, player) in oldPlayersByScreen {
            retainPlayerDuringTransition(player, for: screenID, token: retentionTokens[screenID]!)
        }

        cancelPendingGlobalVideoTransition(reason: "superseded")
        globalTransitionGeneration &+= 1
        let generation = globalTransitionGeneration

        let schedulerConfig = WallpaperSchedulerService.shared.config.resolvedDisplayConfig(
            for: firstScreen.wallpaperScreenIdentifier
        )
        let isOnEndMode = schedulerConfig.isEnabled && schedulerConfig.isOnEndMode

        let components = makePlayerComponents(
            for: firstScreen,
            videoURL: videoURL,
            muted: isMuted,
            enableLooping: !isOnEndMode
        )
        pendingGlobalTransitionPlayer = components.player
        pendingGlobalTransitionLooper = components.looper
        applyPlayerAudioPolicy(components.player, muted: isMuted, volume: volume)

        let resourceCleanup = SingleUseAction { [weak self] in
            guard let self else { return }
            for (screenID, player) in oldPlayersByScreen {
                self.endPlayerTransitionRetention(
                    player, for: screenID, matching: retentionTokens[screenID]
                )
                self.releasePlayerIfUnreferenced(player, looper: oldLoopersByScreen[screenID])
            }
            self.releasePlayerIfUnreferenced(components.player, looper: components.looper)
        }
        globalTransitionResourceCleanup = resourceCleanup
        let cancelStage: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if self.globalTransitionGeneration == generation {
                self.cancelPendingGlobalVideoTransition(reason: "preparedGlobalLayerCancelled")
            } else {
                // A newer stage has already acquired any visible owners.
                resourceCleanup.perform()
            }
        }

        let incomingScreenIDs = Set(containersByScreen.keys)
        let leaderScreenID = firstScreen.wallpaperScreenIdentifier
        guard let leaderContainer = containersByScreen[leaderScreenID] else {
            cancelPendingGlobalVideoTransition(reason: "missingLeader")
            return false
        }

        // 只先挂 leader 的隐藏预热层；follower 等 leader 真起播后再挂。
        let leaderLayer = leaderContainer.preparePlayerForCrossfade(components.player, onCancel: cancelStage)
        let warmupStartedAt = Date()
        globalTransitionReadyScreenIDs.removeAll()
        globalTransitionDidBeginCommit = false

        let beginCommitIfReady: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self,
                  self.globalTransitionGeneration == generation,
                  !self.globalTransitionDidBeginCommit,
                  self.globalTransitionReadyScreenIDs.count == incomingScreenIDs.count else { return }
            self.globalTransitionDidBeginCommit = true
            AppLogger.debug(.wallpaper, "Global video warmup completed", metadata: [
                "screens": incomingScreenIDs.sorted().joined(separator: ","),
                "warmupMS": Int(Date().timeIntervalSince(warmupStartedAt) * 1_000)
            ])
            self.commitGlobalSharedVideoTransition(
                generation: generation,
                screens: screens,
                videoURL: videoURL,
                components: components,
                oldPlayersByScreen: oldPlayersByScreen,
                oldLoopersByScreen: oldLoopersByScreen,
                retentionTokens: retentionTokens,
                resourceCleanup: resourceCleanup,
                isOnEndMode: isOnEndMode
            )
        }

        var didBeginFollowerAttachment = false
        let beginFollowerAttachment: @MainActor @Sendable () -> Void = { [weak self, weak player = components.player] in
            guard let self, let player,
                  self.globalTransitionGeneration == generation,
                  !self.globalTransitionDidBeginCommit,
                  !didBeginFollowerAttachment else { return }
            didBeginFollowerAttachment = true

            // 首屏首帧完成后立即播放。先确认时间轴开始推进，
            // 再挂剩余 layer，避免“同时创建”整组停在未解码状态。
            let initialSeconds = player.currentTime().seconds
            if self.shouldPlayNativeVideo(for: firstScreen.wallpaperScreenIdentifier) {
                self.playWallpaperPlayer(
                    player,
                    screenID: firstScreen.wallpaperScreenIdentifier
                )
            }

            // 单屏全局切换：没有 follower，leader ready 即可 commit。
            if screens.count == 1 {
                beginCommitIfReady()
                return
            }

            Task { @MainActor [weak self, weak player] in
                guard let self, let player else { return }
                let playbackDeadline = Date().addingTimeInterval(2.0)
                var playbackAdvanced = self.isPaused
                while !playbackAdvanced, Date() < playbackDeadline {
                    guard self.globalTransitionGeneration == generation,
                          !self.globalTransitionDidBeginCommit else { return }
                    let currentSeconds = player.currentTime().seconds
                    playbackAdvanced = player.rate > 0
                        && initialSeconds.isFinite
                        && currentSeconds.isFinite
                        && abs(currentSeconds - initialSeconds) >= 1.0 / 30.0
                    if !playbackAdvanced {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
                guard playbackAdvanced else {
                    AppLogger.error(.wallpaper, "Global shared video leader did not start before follower attach", metadata: [
                        "initialSeconds": initialSeconds,
                        "currentSeconds": player.currentTime().seconds,
                        "rate": player.rate,
                        "timeControlStatus": player.timeControlStatus.rawValue
                    ])
                    // 不在这里 teardown：留给 timeout 回滚旧画面，避免半截新 layer 暴露。
                    return
                }

                for screen in screens where screen.wallpaperScreenIdentifier != leaderScreenID {
                    let screenID = screen.wallpaperScreenIdentifier
                    guard self.globalTransitionGeneration == generation,
                          !self.globalTransitionDidBeginCommit,
                          let container = containersByScreen[screenID] else { return }
                    let layer = container.preparePlayerForCrossfade(player, onCancel: cancelStage)
                    let layerDeadline = Date().addingTimeInterval(5.0)
                    while Date() < layerDeadline {
                        guard self.globalTransitionGeneration == generation,
                              !self.globalTransitionDidBeginCommit else { return }
                        if layer.isReadyForDisplay {
                            self.globalTransitionReadyScreenIDs.insert(screenID)
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                    guard self.globalTransitionReadyScreenIDs.contains(screenID) else {
                        AppLogger.error(.wallpaper, "Global shared video follower layer not ready", metadata: [
                            "screenID": screenID,
                            "rate": player.rate
                        ])
                        // 单屏失败则整次不 commit，timeout 回滚。
                        return
                    }
                }
                beginCommitIfReady()
            }
        }

        let leaderObserver = leaderLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async {
                guard self.globalTransitionGeneration == generation else { return }
                self.globalTransitionReadyScreenIDs.insert(leaderScreenID)
                beginFollowerAttachment()
            }
        }
        globalTransitionObservers.append(leaderObserver)

        // 被旧壁纸遮住时 layer KVO 可能不发，用 preroll 作为 leader 准备信号。
        // 成功后先起播，再分阶段挂 follower，不在此处 play 全屏。
        Task { @MainActor [weak self, weak player = components.player] in
            guard let self, let player else { return }
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                guard self.globalTransitionGeneration == generation,
                      !self.globalTransitionDidBeginCommit,
                      self.pendingGlobalTransitionPlayer === player else { return }
                if let currentItem = player.currentItem, currentItem.status == .readyToPlay {
                    guard !self.nativePlaybackInterrupted else { return }
                    self.applyPlayerAudioPolicy(player, muted: self.isMuted, volume: self.volume)
                    player.preroll(
                        atRate: Float(self.playbackRate(for: videoURL))
                    ) { success in
                        guard success else { return }
                        Task { @MainActor in
                            guard self.globalTransitionGeneration == generation,
                                  !self.globalTransitionDidBeginCommit,
                                  self.pendingGlobalTransitionPlayer === player else { return }
                            self.globalTransitionReadyScreenIDs.insert(leaderScreenID)
                            beginFollowerAttachment()
                        }
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }

        let timeout = DispatchWorkItem { [weak self] in
            guard let self,
                  self.globalTransitionGeneration == generation,
                  !self.globalTransitionDidBeginCommit else { return }
            NSLog("[VideoWallpaperManager] Global transition timed out before all screens had a first frame; keeping old video")
            self.restoreGlobalTransitionSourceState()
            self.cancelPendingGlobalVideoTransition(reason: "firstFrameTimeout")
        }
        globalTransitionTimeout = timeout
        // 多屏分阶段预热可能比「同时挂层」更久；与 createWindow 跨类型上限对齐。
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: timeout)
        return true
    }

    private func commitGlobalSharedVideoTransition(
        generation: UInt64,
        screens: [NSScreen],
        videoURL: URL,
        components: (player: AVQueuePlayer, looper: AVPlayerLooper?, item: AVPlayerItem),
        oldPlayersByScreen: [String: AVQueuePlayer],
        oldLoopersByScreen: [String: AVPlayerLooper],
        retentionTokens: [String: UUID],
        resourceCleanup: SingleUseAction,
        isOnEndMode: Bool
    ) {
        guard globalTransitionGeneration == generation,
              pendingGlobalTransitionPlayer === components.player else { return }
        let crossfadeCommitStartedAt = Date()

        globalTransitionObservers.forEach { $0.invalidate() }
        globalTransitionObservers.removeAll()
        globalTransitionTimeout?.cancel()
        globalTransitionTimeout = nil
        globalTransitionReadyScreenIDs.removeAll()

        // Promote the one warmed decode pipeline only after every screen has joined it.
        for observer in playbackEndObservers.values {
            NotificationCenter.default.removeObserver(observer)
        }
        playbackEndObservers.removeAll()
        loopers.removeAll()
        for screen in screens {
            players[screen.wallpaperScreenIdentifier] = components.player
        }
        sharedVideoPlayer = components.player
        sharedVideoLooper = components.looper
        sharedVideoItem = components.item
        pendingGlobalTransitionPlayer = nil
        pendingGlobalTransitionLooper = nil
        globalTransitionSourceRollback = nil

        if isOnEndMode {
            onEndModeScreens = Set(screens.map(\.wallpaperScreenIdentifier))
            if let first = screens.first {
                setupPlaybackEndObserver(
                    for: first.wallpaperScreenIdentifier,
                    player: components.player,
                    item: components.item
                )
            }
        } else {
            onEndModeScreens.subtract(screens.map(\.wallpaperScreenIdentifier))
        }

        globalTransitionPendingCompletionScreenIDs = Set(screens.map(\.wallpaperScreenIdentifier))
        let finishOne: @MainActor @Sendable (NSScreen) -> Void = { [weak self] screen in
            guard let self, self.globalTransitionGeneration == generation else { return }
            let screenID = screen.wallpaperScreenIdentifier
            guard self.globalTransitionPendingCompletionScreenIDs.remove(screenID) != nil else { return }
            if let oldPlayer = oldPlayersByScreen[screenID] {
                self.endPlayerTransitionRetention(
                    oldPlayer, for: screenID, matching: retentionTokens[screenID]
                )
                self.releasePlayerIfUnreferenced(oldPlayer, looper: oldLoopersByScreen[screenID])
            }
            self.releaseUnreferencedRegisteredPlayers()
            self.hidePosterImage(for: screenID)
            self.applyCropToScreen(screen)
            self.scheduleVideoLetterboxAnalysis(screenID: screenID, videoURL: videoURL)
            if let window = self.windows[screenID],
               let container = window.contentView as? WallpaperVideoContainerView {
                self.prepareFrameInterpolation(
                    screenID: screenID,
                    screen: screen,
                    videoURL: videoURL,
                    player: components.player,
                    item: components.item,
                    containerView: container
                )
                Self.revealDesktopWallpaperWindow(window)
                self.presentedVideoScreenIDs.insert(screenID)
            }
            guard self.globalTransitionPendingCompletionScreenIDs.isEmpty else { return }

            resourceCleanup.perform()
            if self.globalTransitionResourceCleanup === resourceCleanup {
                self.globalTransitionResourceCleanup = nil
            }
            self.purgeOrphanedVideoPlayers(reason: "globalCrossfadeComplete")
            self.persistState()
            AppLogger.debug(.wallpaper, "Global video crossfade completed", metadata: [
                "screens": screens.map(\.wallpaperScreenIdentifier).sorted().joined(separator: ","),
                "transitionMS": Int(Date().timeIntervalSince(crossfadeCommitStartedAt) * 1_000)
            ])
            NSLog("[VideoWallpaperManager] Global shared-player crossfade completed")
        }

        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let window = windows[screenID],
                  let container = window.contentView as? WallpaperVideoContainerView else {
                finishOne(screen)
                continue
            }
            container.crossfadePreparedPlayer(
                components.player,
                duration: automaticSwitchTransitionDuration
            ) {
                finishOne(screen)
            }
        }

        // Refresh natural size once and apply it to every screen sharing this asset.
        Task { [weak self] in
            let asset = AVURLAsset(url: videoURL)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let size = await Self.orientedPixelSize(of: track) else { return }
            await MainActor.run {
                guard let self, self.globalTransitionGeneration == generation else { return }
                for screen in screens {
                    self.videoSizes[screen.wallpaperScreenIdentifier] = size
                    self.applyCropToScreen(screen)
                }
            }
        }
    }

    private func cancelPendingGlobalVideoTransition(reason: String) {
        let pendingPlayer = pendingGlobalTransitionPlayer
        let pendingLooper = pendingGlobalTransitionLooper
        let resourceCleanup = globalTransitionResourceCleanup
        pendingGlobalTransitionPlayer = nil
        pendingGlobalTransitionLooper = nil
        globalTransitionResourceCleanup = nil
        globalTransitionGeneration &+= 1
        globalTransitionObservers.forEach { $0.invalidate() }
        globalTransitionObservers.removeAll()
        globalTransitionTimeout?.cancel()
        globalTransitionTimeout = nil
        globalTransitionReadyScreenIDs.removeAll()
        globalTransitionDidBeginCommit = false
        globalTransitionPendingCompletionScreenIDs.removeAll()
        // A partially committed global crossfade can show P on one display and
        // A on another although all dictionary entries already point to A.
        // Restore actual owners before cancellation callbacks release resources.
        reconcilePlayerMappingsWithVisibleLayers()
        for window in windows.values {
            (window.contentView as? WallpaperVideoContainerView)?.discardPreparedPlayerTransition()
        }
        resourceCleanup?.perform()
        if let player = pendingPlayer {
            releasePlayerIfUnreferenced(player, looper: pendingLooper)
            NSLog("[VideoWallpaperManager] Cancelled pending global transition: \(reason)")
        }
        // Canceled callbacks may have encountered a player still referenced by
        // another prepared layer. Retry after every prepared layer is detached.
        releaseUnreferencedRegisteredPlayers()
    }

    private func restoreGlobalTransitionSourceState() {
        guard let rollback = globalTransitionSourceRollback else { return }
        currentVideoURL = rollback.currentVideoURL
        currentPosterURL = rollback.currentPosterURL
        videoURLByScreen = rollback.videoURLByScreen
        videoURLByScreenFingerprint = rollback.videoURLByScreenFingerprint
        posterURLByScreen = rollback.posterURLByScreen
        posterURLByScreenFingerprint = rollback.posterURLByScreenFingerprint
        globalTransitionSourceRollback = nil
        persistState()
    }

    /// 全局重建时只返回应显示 MP4 的 `NSScreen`（与 `videoTargetScreenIDs` 对齐）
    private func screensForVideoWallpaperTargets() -> [NSScreen] {
        relinkDisplayStateForCurrentScreens()
        return NSScreen.screens.filter { isVideoWallpaperTarget($0) }
    }

    private func isVideoWallpaperTarget(_ screen: NSScreen) -> Bool {
        (videoTargetScreenIDs.isEmpty && videoTargetScreenFingerprints.isEmpty)
            || videoTargetScreenIDs.contains(screen.wallpaperScreenIdentifier)
            || videoTargetScreenFingerprints.contains(screen.wallpaperScreenFingerprint)
    }

    private struct ExistingVideoWindowEntry {
        let screenID: String
        let window: WallpaperVideoWindow
    }

    /// 查找目标屏已有的视频窗：先 screenID，再按 frame 容差匹配（处理 screenID 抖动）。
    private func existingVideoWindowEntry(for screen: NSScreen) -> ExistingVideoWindowEntry? {
        let screenID = screen.wallpaperScreenIdentifier
        if let window = windows[screenID] {
            return ExistingVideoWindowEntry(screenID: screenID, window: window)
        }

        let targetFrame = screen.frame
        for (existingID, window) in windows {
            if framesApproximatelyEqual(window.frame, targetFrame) {
                return ExistingVideoWindowEntry(screenID: existingID, window: window)
            }
        }
        // screenID 重编号且 frame 已变（唤醒后分辨率/排列调整）时的最后兜底：
        // 用窗口创建时记录的物理屏指纹找回旧窗口。含硬件序列号的指纹跨重编号
        // 稳定；无序列号的屏退化为含位置/分辨率的指纹，此时交由异键窗口收敛处理。
        let targetFingerprint = screen.wallpaperScreenFingerprint
        for (existingID, window) in windows {
            if windowFingerprintByScreenID[existingID] == targetFingerprint {
                return ExistingVideoWindowEntry(screenID: existingID, window: window)
            }
        }
        return nil
    }

    private func framesApproximatelyEqual(_ lhs: NSRect, _ rhs: NSRect, tolerance: CGFloat = 2) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.size.width - rhs.size.width) <= tolerance
            && abs(lhs.size.height - rhs.size.height) <= tolerance
    }

    /// 把运行时窗口/播放器字典从旧 screenID 迁到新 screenID，避免副屏切换时误重建窗口。
    private func rekeyVideoWindowState(from oldScreenID: String, to newScreenID: String) {
        guard oldScreenID != newScreenID else { return }

        if let window = windows.removeValue(forKey: oldScreenID) {
            windows[newScreenID] = window
        }
        if let holdToken = videoSamplingHoldTokens.removeValue(forKey: oldScreenID) {
            videoSamplingHoldTokens[newScreenID] = holdToken
        }
        if let fingerprint = windowFingerprintByScreenID.removeValue(forKey: oldScreenID) {
            windowFingerprintByScreenID[newScreenID] = fingerprint
        }
        if let player = players.removeValue(forKey: oldScreenID) {
            players[newScreenID] = player
        }
        if let looper = loopers.removeValue(forKey: oldScreenID) {
            loopers[newScreenID] = looper
        }
        if let observer = playbackEndObservers.removeValue(forKey: oldScreenID) {
            playbackEndObservers[newScreenID] = observer
        }
        if let itemObserver = playerItemObservers.removeValue(forKey: oldScreenID) {
            playerItemObservers[newScreenID] = itemObserver
        }
        if let token = playerItemObserverTokens.removeValue(forKey: oldScreenID) {
            playerItemObserverTokens[newScreenID] = token
        }
        if let timeout = fadeInTimeouts.removeValue(forKey: oldScreenID) {
            fadeInTimeouts[newScreenID] = timeout
        }
        if let posterToken = posterDisplayTokens.removeValue(forKey: oldScreenID) {
            posterDisplayTokens[newScreenID] = posterToken
        }
        if let size = videoSizes.removeValue(forKey: oldScreenID) {
            videoSizes[newScreenID] = size
        }
        if let crop = videoLetterboxContentCrops.removeValue(forKey: oldScreenID) {
            videoLetterboxContentCrops[newScreenID] = crop
        }
        if let task = videoLetterboxAnalysisTasks.removeValue(forKey: oldScreenID) {
            videoLetterboxAnalysisTasks[newScreenID] = task
        }
        if let decision = frameInterpolationDecisionsByScreen.removeValue(forKey: oldScreenID) {
            frameInterpolationDecisionsByScreen[newScreenID] = decision
        }
        if let analysisTask = frameInterpolationAnalysisTasks.removeValue(forKey: oldScreenID) {
            frameInterpolationAnalysisTasks[newScreenID] = analysisTask
        }
        if let interpolatedURL = frameInterpolatedPlaybackURLByScreen.removeValue(forKey: oldScreenID) {
            frameInterpolatedPlaybackURLByScreen[newScreenID] = interpolatedURL
        }
        if onEndModeScreens.remove(oldScreenID) != nil {
            onEndModeScreens.insert(newScreenID)
        }
        if nativePausedScreenIDs.remove(oldScreenID) != nil {
            nativePausedScreenIDs.insert(newScreenID)
        }
        if let volume = volumeByScreen.removeValue(forKey: oldScreenID) {
            volumeByScreen[newScreenID] = volume
        }
        if let videoURL = videoURLByScreen.removeValue(forKey: oldScreenID) {
            videoURLByScreen[newScreenID] = videoURL
        }
        if let posterURL = posterURLByScreen.removeValue(forKey: oldScreenID) {
            posterURLByScreen[newScreenID] = posterURL
        }
        if videoTargetScreenIDs.remove(oldScreenID) != nil {
            videoTargetScreenIDs.insert(newScreenID)
        }
        if pendingCrossTypeVideoScreenIDs.remove(oldScreenID) != nil {
            pendingCrossTypeVideoScreenIDs.insert(newScreenID)
        }
        if presentedVideoScreenIDs.remove(oldScreenID) != nil {
            presentedVideoScreenIDs.insert(newScreenID)
        }
        if activeDisplaySwitchScreenID == oldScreenID {
            activeDisplaySwitchScreenID = newScreenID
        }
        if let pending = pendingDisplaySwitches.removeValue(forKey: oldScreenID) {
            pendingDisplaySwitches[newScreenID] = PendingDisplayVideoSwitch(
                videoURL: pending.videoURL,
                posterURL: pending.posterURL,
                muted: pending.muted,
                screenID: newScreenID,
                fingerprint: pending.fingerprint,
                screenName: pending.screenName,
                requestedAt: pending.requestedAt
            )
        }
        if let posterTask = posterTasks.removeValue(forKey: oldScreenID) {
            posterTasks[newScreenID] = posterTask
        }

        NSLog("[VideoWallpaperManager] Rekeyed runtime video state \(oldScreenID) → \(newScreenID)")
    }

    /// 创建并配置 AVPlayer + AVPlayerLooper，供 `createWindow` 与窗口复用路径共享。
    /// - Parameters:
    ///   - screen: 目标屏幕
    ///   - videoURL: 视频文件 URL
    ///   - muted: 是否静音
    ///   - hdrMetadataEnabled: 是否应用源视频逐帧 HDR 显示元数据；这是 AVPlayerItem 原生属性，不引入 videoComposition。
    ///   - enableLooping: 是否启用循环播放（"播完即换"模式下为 false）

    /// Merge per-screen AVQueuePlayers that are already decoding the same file.
    /// Used when re-applying the same wallpaper would otherwise early-return with N decoders.
    /// - Returns: true if any player instance was released as a result.
    @discardableResult
    private func coalesceDuplicateDecodersForSameVideos() -> Bool {
        // Group active screens by (video path, on-end mode). Different loop modes cannot share.
        var groups: [String: [String]] = [:]
        for (screenID, player) in players {
            // 合并依据必须是 player 自身锚定的文件，不能读可能已被下一次
            // 单屏 apply 提前改写的 screen/global URL 映射。
            let path = anchoredVideoPath(for: player)
            guard let path, !path.isEmpty else { continue }
            let onEnd = onEndModeScreens.contains(screenID)
            let key = "\(path)|onEnd=\(onEnd)"
            groups[key, default: []].append(screenID)
        }

        var didCoalesce = false
        for (_, screenIDs) in groups where screenIDs.count > 1 {
            // Prefer the existing shared player, else the first screen's player as canonical.
            let canonicalScreenID: String
            let canonicalPlayer: AVQueuePlayer
            if let sharedVideoPlayer,
               let sharedOwner = screenIDs.first(where: { players[$0] === sharedVideoPlayer }) {
                canonicalScreenID = sharedOwner
                canonicalPlayer = sharedVideoPlayer
            } else if let first = screenIDs.first, let player = players[first] {
                canonicalScreenID = first
                canonicalPlayer = player
            } else {
                continue
            }

            let canonicalLooper = loopers[canonicalScreenID]
                ?? (canonicalPlayer === sharedVideoPlayer ? sharedVideoLooper : nil)
            let canonicalItem = (canonicalPlayer === sharedVideoPlayer ? sharedVideoItem : nil)
                ?? canonicalPlayer.currentItem
                ?? canonicalPlayer.items().first
                ?? sourceVideoItemByPlayerID[ObjectIdentifier(canonicalPlayer)]

            for screenID in screenIDs where screenID != canonicalScreenID {
                guard let window = windows[screenID],
                      let containerView = window.contentView as? WallpaperVideoContainerView,
                      let oldPlayer = players[screenID] else {
                    continue
                }
                if oldPlayer === canonicalPlayer { continue }

                let oldLooper = loopers[screenID]
                let hadEndObserver = playbackEndObservers[screenID] != nil
                if hadEndObserver, let observer = playbackEndObservers.removeValue(forKey: screenID) {
                    NotificationCenter.default.removeObserver(observer)
                }
                players[screenID] = canonicalPlayer
                loopers.removeValue(forKey: screenID)
                containerView.playerLayer.videoGravity = .resize
                containerView.attachPlayer(canonicalPlayer)
                if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                    applyCropToScreen(screen)
                    if let canonicalItem {
                        expandPreferredMaximumResolutionIfNeeded(for: canonicalItem, screen: screen)
                    }
                }
                // Drop the now-unreferenced duplicate decoder.
                releasePlayerIfUnreferenced(oldPlayer, looper: oldLooper)
                // Keep a single on-end observer on the shared player.
                rehomePlaybackEndObserverIfNeeded(for: canonicalPlayer, preferredScreenID: canonicalScreenID)
                didCoalesce = true
                NSLog("[VideoWallpaperManager] Coalesced duplicate decoder on \(screenID) → \(canonicalScreenID)")
            }

            // Ensure looper ownership stays under the canonical screen for opportunistic share.
            if let canonicalLooper,
               canonicalPlayer !== sharedVideoPlayer,
               !loopers.values.contains(where: { $0 === canonicalLooper }) {
                loopers[canonicalScreenID] = canonicalLooper
            }

            // If explicit shared mode is on, promote this canonical instance.
            if usesSharedVideoDecoder, sharedVideoPlayer == nil {
                sharedVideoPlayer = canonicalPlayer
                sharedVideoLooper = canonicalLooper
                sharedVideoItem = canonicalItem
            }
        }
        return didCoalesce
    }

    /// Resolve a player for a screen, reusing an existing decode pipeline when possible.
    /// - Explicit global shared mode (`usesSharedVideoDecoder`) always reuses `sharedVideoPlayer`.
    /// - Opportunistic: another screen already playing the same file (same loop mode) shares that player,
    ///   so multi-display same-video setups only keep one VTDecoderXPCService.
    private func resolvePlayerComponents(
        for screen: NSScreen,
        videoURL: URL,
        muted: Bool,
        enableLooping: Bool
    ) -> (player: AVQueuePlayer, looper: AVPlayerLooper?, item: AVPlayerItem) {
        // 默认关闭逐帧 HDR：XDR + macOS 15.x 上偶发桌面层 tone-map 闪暗（窗口 UI 不受影响）。
        // 仅当用户在设置里显式打开 HDR 时才启用。
        let hdrMetadataEnabled = WaifuXPreferences.shared.object(forKey: "hdr_enabled") as? Bool ?? false
        let screenID = screen.wallpaperScreenIdentifier
        if let reusable = findReusablePlayerComponents(
            for: videoURL,
            enableLooping: enableLooping,
            excludingScreenID: screenID,
            attachingScreen: screen
        ) {
            return reusable
        }
        let components = makePlayerComponents(
            for: screen,
            videoURL: videoURL,
            muted: muted,
            hdrMetadataEnabled: hdrMetadataEnabled,
            enableLooping: enableLooping
        )
        if usesSharedVideoDecoder {
            sharedVideoPlayer = components.player
            sharedVideoLooper = components.looper
            sharedVideoItem = components.item
        }
        return components
    }

    /// Look up an existing AVQueuePlayer already decoding `videoURL` that can be attached to another layer.
    private func findReusablePlayerComponents(
        for videoURL: URL,
        enableLooping: Bool,
        excludingScreenID: String?,
        attachingScreen: NSScreen
    ) -> (player: AVQueuePlayer, looper: AVPlayerLooper?, item: AVPlayerItem)? {
        let targetPath = videoURL.standardizedFileURL.path

        if usesSharedVideoDecoder,
           let sharedVideoPlayer,
           let sharedVideoItem,
           playerMatchesVideoURL(
               sharedVideoPlayer,
               targetPath: targetPath
           ) {
            expandPreferredMaximumResolutionIfNeeded(for: sharedVideoItem, screen: attachingScreen)
            return (sharedVideoPlayer, sharedVideoLooper, sharedVideoItem)
        }

        for (existingScreenID, player) in players {
            if let excludingScreenID, existingScreenID == excludingScreenID { continue }
            guard playerMatchesVideoURL(player, targetPath: targetPath) else {
                continue
            }
            let existingIsOnEnd = onEndModeScreens.contains(existingScreenID)
            // Loop vs 播完即换 需要不同的 queue/observer 行为，不可混用同一 player。
            // existingIsOnEnd == true  ⇒ enableLooping 必须 false；反之亦然。
            guard existingIsOnEnd == !enableLooping else { continue }
            // Looper 刚创建时 queue 可能还是空的。以前这里直接
            // continue，导致“同时设置两屏同文件”各建一条解码管线；
            // 等第一屏已播放后再加入却正常，就是这个时序窗口。
            guard let item = player.currentItem
                    ?? player.items().first
                    ?? sourceVideoItemByPlayerID[ObjectIdentifier(player)] else { continue }

            // 机会式复用限制：统计该 player 已挂载的、与目标屏刷新率相同的屏幕数。
            // 相同刷新率的屏 VSync 信号频率一致，单 player 同时对齐多路时竞争更激烈：
            //   实测：3块 4K 120Hz 共享 1 路 player → 卡顿；各自独立 → 不卡。
            // 不同刷新率（如 60Hz + 120Hz）的屏 VSync 信号天然错开，共享无竞争，不限制。
            // 显式全局同步（usesSharedVideoDecoder）路径已在上方优先返回，不受此限制。
            let attachingRate = attachingScreen.maximumFramesPerSecond
            let sameRateShareCount = players
                .compactMap { screenID, p -> NSScreen? in
                    guard p === player, screenID != excludingScreenID else { return nil }
                    return NSScreen.screens.first { $0.wallpaperScreenIdentifier == screenID }
                }
                .filter { $0.maximumFramesPerSecond == attachingRate }
                .count
            guard sameRateShareCount < maxOpportunisticShareScreenCount else {
                NSLog("[VideoWallpaperManager] Opportunistic share skipped for \(attachingScreen.localizedName) (\(attachingRate)Hz): player already shared by \(sameRateShareCount) same-rate screens (limit \(maxOpportunisticShareScreenCount))")
                continue
            }

            let looper: AVPlayerLooper?
            if player === sharedVideoPlayer {
                looper = sharedVideoLooper
            } else {
                looper = loopers[existingScreenID]
            }
            expandPreferredMaximumResolutionIfNeeded(for: item, screen: attachingScreen)
            NSLog("[VideoWallpaperManager] Reusing existing player for \(videoURL.lastPathComponent) on \(attachingScreen.localizedName) (from \(existingScreenID))")
            return (player, looper, item)
        }
        return nil
    }

    private func anchoredVideoPath(for player: AVQueuePlayer) -> String? {
        let playerID = ObjectIdentifier(player)
        if let anchoredPath = anchoredVideoPathByPlayerID[playerID] {
            return anchoredPath
        }

        // 兼容锚点机制引入前已存在的 player：优先从活跃 item 反查并补建锚点。
        if let assetURL = (player.currentItem?.asset as? AVURLAsset)?.url
            ?? (player.items().first?.asset as? AVURLAsset)?.url {
            let assetPath = assetURL.standardizedFileURL.path
            anchoredVideoPathByPlayerID[playerID] = assetPath
            return assetPath
        }
        return nil
    }

    private func playerMatchesVideoURL(_ player: AVQueuePlayer, targetPath: String) -> Bool {
        // 锚点一旦存在就是该解码管线的唯一事实源。
        // 不允许已被单屏切换改写的全局/每屏 URL 覆盖它。
        anchoredVideoPath(for: player) == targetPath
    }

    private func screenIDsReferencingPlayer(_ player: AVQueuePlayer) -> [String] {
        players.compactMap { screenID, candidate in
            candidate === player ? screenID : nil
        }
    }

    private func enqueueSharedFollowerAttachment(screenID: String, player: AVQueuePlayer) {
        let playerID = ObjectIdentifier(player)
        pendingSharedFollowerScreenIDsByPlayerID[playerID, default: []].insert(screenID)
        scheduleSharedFollowerAttachments(for: player)
    }

    /// 严格复制“单屏已播放后再加入屏幕”的成功路径。
    /// 共享 player 时间轴未推进前不附加 follower layer；每加一屏
    /// 都等它首帧 ready 后再加下一屏，避免同一 run loop 批量挂层。
    private func scheduleSharedFollowerAttachments(for player: AVQueuePlayer) {
        let playerID = ObjectIdentifier(player)
        guard sharedFollowerAttachmentTasks[playerID] == nil else { return }

        let task = Task { @MainActor [weak self, weak player] in
            guard let self, let player else { return }
            let initialSeconds = player.currentTime().seconds
            let playbackDeadline = Date().addingTimeInterval(30)
            var playbackAdvanced = self.isPaused
            while !playbackAdvanced, Date() < playbackDeadline {
                guard self.screenIDsReferencingPlayer(player).count >= 2 else {
                    self.pendingSharedFollowerScreenIDsByPlayerID.removeValue(forKey: playerID)
                    self.sharedFollowerAttachmentTasks.removeValue(forKey: playerID)
                    return
                }
                let currentSeconds = player.currentTime().seconds
                playbackAdvanced = player.rate > 0
                    && initialSeconds.isFinite
                    && currentSeconds.isFinite
                    && currentSeconds - initialSeconds >= 1.0 / 30.0
                if !playbackAdvanced {
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }

            guard playbackAdvanced else {
                AppLogger.error(.wallpaper, "Shared video leader did not start before follower attach", metadata: [
                    "owners": self.screenIDsReferencingPlayer(player).sorted().joined(separator: ","),
                    "rate": player.rate,
                    "timeControlStatus": player.timeControlStatus.rawValue
                ])
                self.sharedFollowerAttachmentTasks.removeValue(forKey: playerID)
                return
            }

            while let screenID = self.pendingSharedFollowerScreenIDsByPlayerID[playerID]?.sorted().first {
                self.pendingSharedFollowerScreenIDsByPlayerID[playerID]?.remove(screenID)
                guard self.players[screenID] === player,
                      let window = self.windows[screenID],
                      let container = window.contentView as? WallpaperVideoContainerView else {
                    continue
                }

                container.attachPlayer(player)
                CATransaction.flush()
                AppLogger.debug(.wallpaper, "Shared video follower attached after leader playback", metadata: [
                    "screenID": screenID,
                    "currentSeconds": player.currentTime().seconds,
                    "rate": player.rate
                ])

                let layerDeadline = Date().addingTimeInterval(5)
                while Date() < layerDeadline, !container.playerLayer.isReadyForDisplay {
                    guard self.players[screenID] === player else { break }
                    try? await Task.sleep(for: .milliseconds(16))
                }
                guard self.players[screenID] === player,
                      container.playerLayer.isReadyForDisplay else {
                    AppLogger.error(.wallpaper, "Shared video follower layer did not become ready", metadata: [
                        "screenID": screenID,
                        "currentSeconds": player.currentTime().seconds
                    ])
                    break
                }
            }

            if self.pendingSharedFollowerScreenIDsByPlayerID[playerID]?.isEmpty != false {
                self.pendingSharedFollowerScreenIDsByPlayerID.removeValue(forKey: playerID)
            }
            self.sharedFollowerAttachmentTasks.removeValue(forKey: playerID)
            if self.pendingSharedFollowerScreenIDsByPlayerID[playerID]?.isEmpty == false {
                self.scheduleSharedFollowerAttachments(for: player)
            }
        }
        sharedFollowerAttachmentTasks[playerID] = task
    }

    /// When a larger display attaches to a shared decode pipeline, raise the item's
    /// preferredMaximumResolution so decode isn't stuck at the smaller screen's limit.
    private func expandPreferredMaximumResolutionIfNeeded(for item: AVPlayerItem, screen: NSScreen) {
        let scale = screen.backingScaleFactor
        let width = screen.frame.width * scale
        let height = screen.frame.height * scale
        let current = item.preferredMaximumResolution
        let nextWidth = max(current.width, width)
        let nextHeight = max(current.height, height)
        if nextWidth > current.width || nextHeight > current.height {
            item.preferredMaximumResolution = CGSize(width: nextWidth, height: nextHeight)
        }
    }

    @discardableResult
    private func retainPlayerDuringTransition(
        _ player: AVQueuePlayer,
        for screenID: String,
        token: UUID = UUID()
    ) -> UUID {
        let id = ObjectIdentifier(player)
        transitionRetainedPlayers[id] = player
        transitionRetainedPlayerOwners[id, default: []].insert(screenID)
        transitionRetentionTokens[id, default: [:]][screenID] = token
        transitionRetentionStartedAt[id] = Date()
        return token
    }

    private func endPlayerTransitionRetention(
        _ player: AVQueuePlayer,
        for screenID: String,
        matching token: UUID? = nil
    ) {
        let id = ObjectIdentifier(player)
        if let token, transitionRetentionTokens[id]?[screenID] != token { return }
        transitionRetainedPlayerOwners[id]?.remove(screenID)
        transitionRetentionTokens[id]?.removeValue(forKey: screenID)
        if transitionRetainedPlayerOwners[id]?.isEmpty != false {
            transitionRetainedPlayerOwners.removeValue(forKey: id)
            transitionRetentionTokens.removeValue(forKey: id)
            transitionRetainedPlayers.removeValue(forKey: id)
            transitionRetentionStartedAt.removeValue(forKey: id)
        }
    }

    /// Pause/clear a player only when no window still references it (shared multi-display case).
    /// When other screens still share the player, rehome any looper ownership so looping stays alive.
    private func releasePlayerIfUnreferenced(
        _ player: AVQueuePlayer,
        looper: AVPlayerLooper? = nil
    ) {
        // It may already be absent from `players` while one or more screens still
        // show it as the outgoing frame during their independent black transitions.
        guard transitionRetainedPlayers[ObjectIdentifier(player)] == nil,
              player !== pendingGlobalTransitionPlayer else { return }
        let remainingOwners = screenIDsReferencingPlayer(player)
        if !remainingOwners.isEmpty {
            // Opportunistic share: first owner may have held the looper entry.
            // Rehome it under a remaining screen so ARC doesn't kill seamless looping.
            if let looper,
               player !== sharedVideoPlayer,
               !loopers.values.contains(where: { $0 === looper }),
               let newOwner = remainingOwners.first {
                loopers[newOwner] = looper
            }
            return
        }
        guard !windows.values.contains(where: { window in
            (window.contentView as? WallpaperVideoContainerView)?.references(player: player) == true
        }) else { return }

        disposePlayerPipeline(player, looper: looper)
    }

    private func playerLooper(for player: AVQueuePlayer, preferredScreenID: String) -> AVPlayerLooper? {
        if players[preferredScreenID] === player, let looper = loopers[preferredScreenID] { return looper }
        if player === sharedVideoPlayer, let looper = sharedVideoLooper { return looper }
        for (screenID, owner) in players where owner === player {
            if let looper = loopers[screenID] { return looper }
        }
        return playerLeakAuditEntries[ObjectIdentifier(player)]?.looper
    }

    private func reconcilePlayerMappingsWithVisibleLayers() {
        for (screenID, window) in windows {
            guard let container = window.contentView as? WallpaperVideoContainerView,
                  let visiblePlayer = container.playerLayer.player as? AVQueuePlayer,
                  players[screenID] !== visiblePlayer else { continue }
            let looper = playerLooper(for: visiblePlayer, preferredScreenID: screenID)
            players[screenID] = visiblePlayer
            loopers.removeValue(forKey: screenID)
            if let looper, visiblePlayer !== sharedVideoPlayer,
               !loopers.values.contains(where: { $0 === looper }) {
                loopers[screenID] = looper
            }
        }
    }

    private func releaseUnreferencedRegisteredPlayers() {
        // Snapshot because releasing a pipeline removes its audit entry.
        let entries = playerLeakAuditEntries
        for (_, entry) in entries {
            guard let player = entry.player else { continue }
            releasePlayerIfUnreferenced(player, looper: entry.looper)
        }
    }

    /// After the screen that owned AVPlayerItemDidPlayToEndTime is torn down,
    /// attach the observer to another screen that still shares the same player.
    private func rehomePlaybackEndObserverIfNeeded(
        for player: AVQueuePlayer,
        preferredScreenID: String?
    ) {
        let alreadyObserved = playbackEndObservers.keys.contains { id in
            players[id] === player
        }
        guard !alreadyObserved else { return }

        let candidates = screenIDsReferencingPlayer(player).filter(onEndModeScreens.contains)
        guard let newOwner = preferredScreenID.flatMap({ candidates.contains($0) ? $0 : nil })
                ?? candidates.first,
              let item = player.currentItem ?? player.items().first else {
            return
        }
        setupPlaybackEndObserver(for: newOwner, player: player, item: item)
    }

    private func assignPlayerComponents(
        _ components: (player: AVQueuePlayer, looper: AVPlayerLooper?, item: AVPlayerItem),
        to screenID: String
    ) {
        let isSharedInstance = usesSharedVideoDecoder
            || components.player === sharedVideoPlayer
            || players.contains { id, player in id != screenID && player === components.player }
        if isSharedInstance {
            // Shared pipeline: keep a single looper entry under one owner screen
            // (or none when global sharedVideoLooper owns the lifecycle).
            if usesSharedVideoDecoder || components.player === sharedVideoPlayer {
                loopers.removeValue(forKey: screenID)
            } else if let looper = components.looper {
                if !loopers.values.contains(where: { $0 === looper }) {
                    loopers[screenID] = looper
                } else {
                    loopers.removeValue(forKey: screenID)
                }
            } else {
                loopers.removeValue(forKey: screenID)
            }
        } else if let looper = components.looper {
            loopers[screenID] = looper
        } else {
            loopers.removeValue(forKey: screenID)
        }
        players[screenID] = components.player
    }

    private func makePlayerComponents(
        for screen: NSScreen,
        videoURL: URL,
        muted: Bool,
        hdrMetadataEnabled: Bool = true,
        enableLooping: Bool = true
    ) -> (player: AVQueuePlayer, looper: AVPlayerLooper?, item: AVPlayerItem) {
        let playerItem = AVPlayerItem(url: videoURL)
        if #available(macOS 11.0, *) {
            playerItem.appliesPerFrameHDRDisplayMetadata = hdrMetadataEnabled
        }

        // 计算屏幕物理像素分辨率，用于后续所有与分辨率/码率相关的限制。
        // 共享解码时按全部目标屏中最大物理分辨率设上限，避免外屏糊/内屏过解。
        let sizingScreens = usesSharedVideoDecoder ? screensForVideoWallpaperTargets() : [screen]
        var screenPixelWidth: CGFloat = 0
        var screenPixelHeight: CGFloat = 0
        for s in sizingScreens {
            let scale = s.backingScaleFactor
            screenPixelWidth = max(screenPixelWidth, s.frame.width * scale)
            screenPixelHeight = max(screenPixelHeight, s.frame.height * scale)
        }

        // 1) 动态峰值码率限制（仅对网络流有意义）
        // preferredPeakBitRate 是 AVFoundation 自适应码率选轨的 hint，对本地单码率
        // 文件（MP4/MOV）无效果，不设即可（默认 0 = 无限制）。
        // 网络流（HLS 等）才需要限制，按屏幕分辨率 + 30fps 估算合理上限：
        //   公式：totalPixels × fps × bitsPerPixelPerFrame
        //   H.265 良好质量约 0.05 bits/pixel/frame：
        //   4K@30fps → 3840×2160×30×0.05 ≈ 12.4 Mbps（合理）
        //   4K@120fps → 3840×2160×120×0.05 ≈ 49.8 Mbps
        if !videoURL.isFileURL {
            let totalPixels = screenPixelWidth * screenPixelHeight
            let estimatedBitrate = totalPixels * 30 * 0.05  // 保守按 30fps 估算，避免过限
            let maxBitrate: Double = 80_000_000             // 80 Mbps 硬上限
            playerItem.preferredPeakBitRate = min(estimatedBitrate, maxBitrate)
        }
        // 本地文件保持默认 0（无限制），让 AVFoundation 自行决定缓冲分配。

        // 2) 解码分辨率上限
        playerItem.preferredMaximumResolution = CGSize(width: screenPixelWidth, height: screenPixelHeight)

        if #available(macOS 10.15, *) {
            playerItem.seekingWaitsForVideoCompositionRendering = false
        }
        playerItem.audioTimePitchAlgorithm = .timeDomain
        if videoURL.isFileURL {
            // 外置盘（含慢速 USB HDD）IO 带宽有限，需要更大的前向缓冲防止 stall；
            // 内置盘超大文件收紧缓冲，避免 page cache 压力过高；
            // 内置盘普通文件使用标准缓冲。
            let isExternal = Self.isExternalVolume(videoURL)
            let effectiveBufferDuration: TimeInterval = {
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: videoURL.path))?[.size] as? UInt64 ?? 0
                let isLargeFile = fileSize > 1_000_000_000
                if isExternal {
                    // 外置盘：大文件给更多缓冲，应对 4K 高码率 + 慢速 IO
                    return isLargeFile
                        ? externalVolumeLargeVideoForwardBufferDuration
                        : externalVolumeVideoForwardBufferDuration
                } else {
                    // 内置盘：大文件适当收紧，普通文件走标准
                    return isLargeFile
                        ? largeLocalVideoForwardBufferDuration
                        : localVideoForwardBufferDuration
                }
            }()
            playerItem.preferredForwardBufferDuration = effectiveBufferDuration
        }

        let queuePlayer = AVQueuePlayer()
        queuePlayer.actionAtItemEnd = .none
        // Helper 的桌面视频不跟随前台应用切换暂停，显式暂停仍由管理器控制。
        queuePlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        let screenVolume = volume(for: screen)
        // 先设置播放器级音量；此时队列通常为空，所以还需要单独处理模板 item。
        applyPlayerAudioPolicy(queuePlayer, muted: muted, volume: screenVolume)
        // AVPlayerLooper 会基于 templateItem 复制循环 item，模板本身必须先禁用音频轨。
        applyPlayerItemAudioPolicy(playerItem, muted: muted)
        // 外置盘：IO 带宽有限，开启防卡顿等待让系统在 stall 前提前缓冲。
        // 内置盘本地短环壁纸：关闭等待，避免 looper/IO 边界把 AVPlayerLayer 闪黑一帧。
        // 网络源仍走系统默认「尽量不卡顿」策略。
        if videoURL.isFileURL {
            queuePlayer.automaticallyWaitsToMinimizeStalling = Self.isExternalVolume(videoURL)
        } else {
            queuePlayer.automaticallyWaitsToMinimizeStalling = true
        }
        queuePlayer.preventsDisplaySleepDuringVideoPlayback = false

        var looper: AVPlayerLooper? = nil
        if enableLooping {
            looper = AVPlayerLooper(player: queuePlayer, templateItem: playerItem)
        } else {
            queuePlayer.insert(playerItem, after: nil)
        }
        registerPlayerForLeakAudit(queuePlayer, looper: looper)

        let playerID = ObjectIdentifier(queuePlayer)
        anchoredVideoPathByPlayerID[playerID] = videoURL.standardizedFileURL.path
        sourceVideoItemByPlayerID[playerID] = playerItem

        return (queuePlayer, looper, playerItem)
    }

    /// 判断视频文件是否位于外置卷宗（如 USB HDD/SSD、NAS 等）。
    /// 用于决定播放缓冲策略：外置盘 IO 带宽受限，需要更大的前向缓冲。
    static func isExternalVolume(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.volumeIsInternalKey])
        // volumeIsInternal 为 nil（无法读取）时保守按内置处理，避免误判
        return values?.volumeIsInternal == false
    }

    private func applyPlayerAudioPolicy(_ player: AVQueuePlayer, muted: Bool, volume: Double) {
        // 播放器级策略负责系统可见的静音/音量，以及当前已进入队列的 item。
        player.isMuted = muted
        player.volume = muted ? 0 : Float(volume)
        for item in player.items() {
            applyPlayerItemAudioPolicy(item, muted: muted)
        }
    }

    private func applyPlayerItemAudioPolicy(_ item: AVPlayerItem, muted: Bool) {
        // item 级策略负责直接禁用音频轨，避免静音壁纸仍建立音频输出链路。
        setLoadedAudioTracksEnabled(!muted, for: item)

        if muted {
            Task { @MainActor [weak self, weak item] in
                guard let self, let item else { return }
                _ = try? await item.asset.loadTracks(withMediaType: .audio)
                guard self.isMuted else { return }
                // asset 音频轨可能稍后才加载完成，异步返回后再禁用一次 item tracks。
                setLoadedAudioTracksEnabled(false, for: item)
            }
        }
    }

    private func setLoadedAudioTracksEnabled(_ enabled: Bool, for item: AVPlayerItem) {
        // 只切换音频轨，不影响视频轨播放，确保静音壁纸仍能正常渲染画面。
        for track in item.tracks where track.assetTrack?.mediaType == .audio {
            track.isEnabled = enabled
        }
    }

    private func createWindow(for screen: NSScreen, videoURL: URL, muted: Bool) throws {
        guard !isTerminating, !Task.isCancelled else { throw CancellationError() }
        guard BackgroundRuntimeRole.allowsDesktopRendering else { throw CocoaError(.featureUnsupported) }
        let screenID = screen.wallpaperScreenIdentifier
        // 全屏覆盖（含菜单栏条带下方）。不透明窗口：切换时已先把静态帧写入系统桌面
        // 并让菜单栏完成采样，不再需要半透明持续合成（与 Scene 渲染器同一策略）。
        let frame = screen.frame

        let window = WallpaperVideoWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.setFrame(frame, display: true)
        window.level = isImmersionModeActive
            ? ImmersionModeManager.wallpaperWindowLevel
            : .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // 不透明窗口：菜单栏采样已在切换前的桌面暴露窗口期完成，不需要半透明合成。
        window.isOpaque = true
        // EDR 激活的屏上，AVPlayerLayer 的视频合成若走扩展色域链会比静态图明显偏暗
        // （视频 EOTF/SDR 参照与图像 sRGB 转换不一致）。把窗口锁回非扩展 sRGB，
        // 让视频与桌面静态图（sRGB ICC）在同一合成基准下处理。
        // 参考：NSWindow.colorSpace（AppKit）与 WWDC21 "Explore HDR rendering with EDR"
        // 反向用法——官方示例用它提升到 extended，这里显式钉住非扩展。
        window.colorSpace = NSColorSpace.sRGB
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false  // ⚠️ 防止 close() 时自动释放（由我们手动管理生命周期）
        window.ignoresMouseEvents = true
        window.isMovable = false
        window.animationBehavior = .none  // 禁止系统自动触发动画（避免激活策略变化时误触发）

        let containerView = WallpaperVideoContainerView(frame: CGRect(origin: .zero, size: frame.size))
        containerView.autoresizingMask = [.width, .height]
        window.contentView = containerView

        // 检查该屏幕是否使用"播完即换"模式
        let schedulerConfig = WallpaperSchedulerService.shared.config.resolvedDisplayConfig(for: screenID)
        let isOnEndMode = schedulerConfig.isEnabled && schedulerConfig.isOnEndMode

        // 统一使用 AVPlayerLooper 简单循环播放原视频；同文件多屏机会式共享解码管线。
        let playbackURL = videoURL
        let components = resolvePlayerComponents(
            for: screen,
            videoURL: playbackURL,
            muted: muted,
            enableLooping: !isOnEndMode
        )
        // 同一次多屏应用会依次进入 createWindow，但所有屏拿到的是同一个
        // AVQueuePlayer。只有第一个引用者可以负责启动这条共享管线的 preroll；
        // 若每个屏都同时对同一个尚未启动的 player 调 preroll，部分视频会让
        // AVFoundation 的启动回调互相等待，表现为两个屏一起设置时永久卡首帧。
        // 后续屏只观察自己的 AVPlayerLayer，领头屏开始播放后自然收到首帧。
        let isSharedWarmupFollower = !screenIDsReferencingPlayer(components.player).isEmpty
        assignPlayerComponents(components, to: screenID)

        containerView.playerLayer.videoGravity = .resize
        if !isSharedWarmupFollower {
            containerView.attachPlayer(components.player)
        }

        // 异步加载视频真实尺寸并缓存，加载完后重算 crop（首次用 fallback 屏尺寸）。
        Task { [weak self, weak player = components.player, weak window, videoURL] in
            let asset = AVURLAsset(url: videoURL)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let size = await Self.orientedPixelSize(of: track) else { return }
            await MainActor.run {
                guard let self, let player, let window,
                      self.players[screenID] === player,
                      self.windows[screenID] === window,
                      self.anchoredVideoPath(for: player) == videoURL.standardizedFileURL.path else { return }
                self.videoSizes[screenID] = size
                self.applyCropToScreen(screen)
            }
        }

        // 应用噪点纹理叠加（桌面壁纸颗粒蒙层，由 Settings 开关独立控制）
        let grainEnabled = ArcBackgroundSettings.shared.grainTextureEnabled
        if grainEnabled {
            containerView.showGrainOverlay(intensity: ArcBackgroundSettings.shared.grainIntensity)
        }

        windows[screenID] = window
        windowFingerprintByScreenID[screenID] = screen.wallpaperScreenFingerprint
        players[screenID] = components.player
        applyCropToScreen(screen)
        scheduleVideoLetterboxAnalysis(screenID: screenID, videoURL: videoURL)
        prepareFrameInterpolation(
            screenID: screenID,
            screen: screen,
            videoURL: videoURL,
            player: components.player,
            item: components.item,
            containerView: containerView
        )

        // 跨类型启动放在旧 Web/Scene 后方预热。普通启动也不能用严格 alpha=0，
        // 否则桌面层窗口可能拿不到 WindowServer surface，AVPlayerLayer 的首帧
        // 就绪事件永远不来；用近透明值保持可合成，首帧到达后再正式 reveal。
        // 菜单栏/非 key 时只 orderBack 仍可能拿不到 surface，需 orderFrontRegardless
        // 再压回 desktop 层，否则 isReadyForDisplay 一直不来，表现为“要点一下才变”。
        let isCrossTypeWarmup = pendingCrossTypeVideoScreenIDs.contains(screenID)
        // 预热期统一 alpha=0（完全隐藏），避免 orderFrontRegardless 时把黑窗闪到旧 Scene/Web 上方；
        // 首帧就绪后由 presentPreparedVideo / commitPreparedContent 正式 reveal。
        window.alphaValue = 0
        window.orderFrontRegardless()
        window.orderBack(nil)
        window.displayIfNeeded()
        CATransaction.flush()

        // 视频加载期间先显示封面图，避免黑屏（同步关闭时尤为关键）
        showPosterImage(for: screenID)

        // AVPlayerLooper 会复制 templateItem 放进队列；传入 Looper 的原始 item
        // 可能永远保持 .unknown，即使队列里的副本已经能够解码。因此不能等待
        // components.item.status 再调用 play。先在旧壁纸后方启动解码，并直接以
        // AVPlayerLayer 的首个可显示帧作为提交条件。
        let player = components.player
        // 同一屏幕可能在前一个 AVPlayerItem 尚未 ready 时再次收到“下一张/设置”请求。
        // 旧 KVO 回调和旧超时不能仅凭 screenID 操作，否则会误删后一次请求刚创建的
        // window / observer，最终表现为连续点击后当前壁纸再也切不走。
        let readinessToken = UUID()
        playerItemObserverTokens[screenID] = readinessToken
        let presentPreparedVideo: @MainActor @Sendable () async -> Void = { [weak self, weak window] in
            guard let self, let window,
                  self.playerItemObserverTokens[screenID] == readinessToken,
                  self.windows[screenID] === window else { return }
            // 清理 observer 和超时
            self.playerItemObservers[screenID]?.invalidate()
            self.playerItemObservers.removeValue(forKey: screenID)
            self.playerItemObserverTokens.removeValue(forKey: screenID)
            self.fadeInTimeouts[screenID]?.cancel()
            self.fadeInTimeouts.removeValue(forKey: screenID)
            // 预卷或真实 layer 首帧已经完成，此时才移除封面并提交切换。
            // 全局手动暂停时必须继续保留 poster；新建的 AVPlayer 尚未有
            // 可显示帧，提前隐藏会把暂停中的桌面变成纯黑。
            if self.shouldPlayNativeVideo(for: screenID) {
                self.hidePosterImage(for: screenID)
            }
            // Looper 可能在预热期间插入新的循环 item，提交前再次同步音频策略。
            let screenVolume = self.volumeByScreen[screenID] ?? self.volume
            self.applyPlayerAudioPolicy(player, muted: self.isMuted, volume: screenVolume)
            if self.shouldPlayNativeVideo(for: screenID) {
                self.playWallpaperPlayer(player, screenID: screenID)
            }
            if self.screenIDsReferencingPlayer(player).count > 1 {
                self.scheduleSharedFollowerAttachments(for: player)
            }

            if self.pendingCrossTypeVideoScreenIDs.contains(screenID) {
                self.pendingCrossTypeVideoScreenIDs.remove(screenID)
                guard let transitionScreen = NSScreen.screens.first(where: {
                    $0.wallpaperScreenIdentifier == screenID
                }) else {
                    self.teardownWindow(for: screenID)
                    return
                }
                let activeToken = self.videoSamplingOwnershipByScreen[screenID].flatMap {
                    WallpaperCrossTypeTransitionCoordinator.shared.isCurrent($0, on: transitionScreen) ? $0 : nil
                }
                await WallpaperCrossTypeTransitionCoordinator.shared.commitPreparedContent(
                    on: [transitionScreen],
                    requestToken: activeToken,
                    revealPreparedContent: {
                        Self.revealDesktopWallpaperWindow(window)
                    },
                    teardownOldContent: {
                        await WallpaperEngineXBridge.shared.ensureStoppedForNonCLIWallpaperForTransition(
                            for: transitionScreen
                        )
                        StaticImageWallpaperOverlayManager.shared.clearState(for: transitionScreen)
                        window.orderFrontRegardless()
                        window.orderBack(nil)
                    }
                )
                guard self.windows[screenID] === window else { return }
                self.presentedVideoScreenIDs.insert(screenID)
                self.scheduleDisplaySwitchStableRelease(screenID: screenID, reason: "crossTypeVideoReady")
                return
            }

            self.presentDesktopWallpaperWindow(window, animated: Self.shouldAnimateDesktopPresentation)
            self.presentedVideoScreenIDs.insert(screenID)
            self.scheduleDisplaySwitchStableRelease(screenID: screenID, reason: "windowReady")
        }

        let observer = containerView.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
            guard change.newValue == true else { return }
            Task { @MainActor in
                await presentPreparedVideo()
            }
        }
        playerItemObservers[screenID] = observer

        // Looper 异步把 templateItem 的副本放入队列。窗口在旧 Scene/Web 后方时，
        // WindowServer 可能对完全遮挡的 AVPlayerLayer 做合成裁剪，导致 layer 的
        // isReadyForDisplay 永远不变。等待真实 currentItem 后用 AVPlayer.preroll；
        // preroll 完成代表媒体已准备播放，不依赖窗口可见性，随后才开始短黑场。
        let warmupVolume = volumeByScreen[screenID] ?? volume
        applyPlayerAudioPolicy(player, muted: isMuted, volume: warmupVolume)
        if !isSharedWarmupFollower {
            // 菜单栏切换时 isReadyForDisplay 回调可能延迟。仅在已有可显示帧或媒体已
            // readyToPlay 时才走 0.18s 短延迟强制 reveal；禁止在媒体未就绪/失败时把
            // 纯黑窗口抬到不透明并提前掐断失败检测。
            if !isCrossTypeWarmup {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self, weak containerView, weak player, weak window] in
                    Task { @MainActor in
                        guard let self, let containerView, let player, let window,
                              self.playerItemObserverTokens[screenID] == readinessToken,
                              self.windows[screenID] === window else { return }
                        guard containerView.playerLayer.isReadyForDisplay
                                || player.currentItem?.status == .readyToPlay else { return }
                        await presentPreparedVideo()
                    }
                }
            }
            Task { @MainActor [weak self, weak player, weak window] in
                guard let self, let player, let window else { return }
                let deadline = Date().addingTimeInterval(30)
                while Date() < deadline {
                    guard self.playerItemObserverTokens[screenID] == readinessToken,
                          self.windows[screenID] === window else { return }
                    if let currentItem = player.currentItem {
                        if currentItem.status == .failed {
                            self.playerItemObservers[screenID]?.invalidate()
                            self.playerItemObservers.removeValue(forKey: screenID)
                            self.playerItemObserverTokens.removeValue(forKey: screenID)
                            self.fadeInTimeouts[screenID]?.cancel()
                            self.fadeInTimeouts.removeValue(forKey: screenID)
                            let wasCrossType = self.pendingCrossTypeVideoScreenIDs.remove(screenID) != nil
                            AppLogger.error(.wallpaper, "Video warmup item failed", metadata: [
                                "screenID": screenID,
                                "video": videoURL.lastPathComponent,
                                "crossType": wasCrossType,
                                "error": currentItem.error?.localizedDescription ?? "nil"
                            ])
                            // 解码失败绝不抬出纯黑窗口：直接拆除失败窗，跨类型路径保留旧壁纸可见。
                            self.teardownWindow(for: screenID)
                            return
                        }
                        if currentItem.status == .readyToPlay {
                            guard !self.nativePlaybackInterrupted else { return }
                            self.applyPlayerAudioPolicy(player, muted: self.isMuted, volume: warmupVolume)
                            if self.shouldPlayNativeVideo(for: screenID) {
                                self.playWallpaperPlayer(player, screenID: screenID)
                            }
                            player.preroll(
                                atRate: Float(self.playbackRate(forScreenID: screenID))
                            ) { success in
                                Task { @MainActor in
                                    guard player.currentItem?.status != .failed else { return }
                                    // preroll 失败也强制 reveal：菜单栏路径上 success=false 很常见，
                                    // 继续等 isReadyForDisplay 会卡到用户点一下才动。
                                    await presentPreparedVideo()
                                    if !success {
                                        AppLogger.debug(.wallpaper, "Video preroll reported failure; forced reveal", metadata: [
                                            "screenID": screenID,
                                            "video": videoURL.lastPathComponent
                                        ])
                                    }
                                }
                            }
                            return
                        }
                    }
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
            }
        } else {
            AppLogger.debug(.wallpaper, "Shared video follower waiting for leader warmup", metadata: [
                "screenID": screenID,
                "video": videoURL.lastPathComponent,
                "owners": screenIDsReferencingPlayer(player).filter { $0 != screenID }.sorted().joined(separator: ",")
            ])
            enqueueSharedFollowerAttachment(screenID: screenID, player: player)
        }
        AppLogger.debug(.wallpaper, "Video first-frame warmup started", metadata: [
            "screenID": screenID,
            "video": videoURL.lastPathComponent,
            "crossType": isCrossTypeWarmup,
            "sharedFollower": isSharedWarmupFollower,
            "queueItems": player.items().count,
            "templateStatus": components.item.status.rawValue
        ])

        // 这里只是损坏文件/解码器无响应的最终保护。正常提交完全由真实首帧触发，
        // 不再依赖 templateItem.status 或人为延时。
        let itemReadyTimeout: TimeInterval = (isCrossTypeWarmup || isSharedWarmupFollower) ? 30.0 : 12.0
        let timeout = DispatchWorkItem { [weak self] in
            guard let self,
                  self.playerItemObserverTokens[screenID] == readinessToken,
                  self.windows[screenID] === window,
                  self.playerItemObservers[screenID] != nil else { return }
            self.playerItemObservers[screenID]?.invalidate()
            self.playerItemObservers.removeValue(forKey: screenID)
            self.playerItemObserverTokens.removeValue(forKey: screenID)
            self.fadeInTimeouts.removeValue(forKey: screenID)
            if self.pendingCrossTypeVideoScreenIDs.remove(screenID) != nil {
                AppLogger.error(.wallpaper, "Cross-type video first-frame timeout", metadata: [
                    "screenID": screenID,
                    "video": videoURL.lastPathComponent,
                    "timeout": itemReadyTimeout,
                    "templateStatus": components.item.status.rawValue,
                    "currentItemStatus": player.currentItem?.status.rawValue ?? -1,
                    "itemError": player.currentItem?.error?.localizedDescription
                        ?? components.item.error?.localizedDescription
                        ?? "nil"
                ])
                self.teardownWindow(for: screenID)
                NSLog("[VideoWallpaperManager] Cross-type video first-frame timeout on \(screenID); old wallpaper kept visible")
                return
            }
            if player.currentItem?.status == .failed || components.item.status == .failed {
                AppLogger.error(.wallpaper, "Video first-frame timeout with failed item; aborting reveal", metadata: [
                    "screenID": screenID,
                    "video": videoURL.lastPathComponent,
                    "itemError": player.currentItem?.error?.localizedDescription
                        ?? components.item.error?.localizedDescription
                        ?? "nil"
                ])
                self.teardownWindow(for: screenID)
                return
            }
            // 超时兜底。全局手动暂停时仍保留封面，避免新播放器尚未
            // 产出帧就把暂停中的桌面揭成黑色。
            if self.shouldPlayNativeVideo(for: screenID) {
                self.hidePosterImage(for: screenID)
            }
            // ready 超时时也会直接播放，所以这里同样要先禁用静音状态下的音频轨。
            let screenVolume = self.volumeByScreen[screenID] ?? self.volume
            self.applyPlayerAudioPolicy(player, muted: self.isMuted, volume: screenVolume)
            if self.shouldPlayNativeVideo(for: screenID) {
                self.playWallpaperPlayer(player, screenID: screenID)
            }
            // 超时路径一律瞬时显现，避免后台再卡在 animator 上。
            self.presentDesktopWallpaperWindow(window, animated: false)
            self.presentedVideoScreenIDs.insert(screenID)
            self.scheduleDisplaySwitchStableRelease(screenID: screenID, reason: "windowReadyTimeout")
        }
        fadeInTimeouts[screenID] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + itemReadyTimeout, execute: timeout)

        // 如果是"播完即换"模式，添加视频播放完成的观察者。
        // 共享同一 AVQueuePlayer 时只挂一个 observer，避免 end 事件被重复派发。
        if isOnEndMode {
            onEndModeScreens.insert(screenID)
            let hasSharedPlaybackObserver = playbackEndObservers.keys.contains { existingScreenID in
                existingScreenID != screenID && players[existingScreenID] === components.player
            }
            if !hasSharedPlaybackObserver {
                setupPlaybackEndObserver(for: screenID, player: components.player, item: components.item)
            }
        } else {
            onEndModeScreens.remove(screenID)
            // 清理旧的播放结束观察者
            if let observer = playbackEndObservers[screenID] {
                NotificationCenter.default.removeObserver(observer)
                playbackEndObservers.removeValue(forKey: screenID)
            }
        }
    }

    /// 为"播完即换"模式设置视频播放完成观察者
    private func setupPlaybackEndObserver(for screenID: String, player: AVQueuePlayer, item: AVPlayerItem) {
        // 移除旧的观察者
        if let oldObserver = playbackEndObservers[screenID] {
            NotificationCenter.default.removeObserver(oldObserver)
            playbackEndObservers.removeValue(forKey: screenID)
        }

        let notificationName = WallpaperSchedulerService.videoPlaybackEndedNotification
        let observer = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak player] _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.players[screenID] === player else { return }

                let attachedOnEndScreenIDs = self.screenIDsReferencingPlayer(player)
                    .filter(self.onEndModeScreens.contains)
                guard !attachedOnEndScreenIDs.isEmpty else { return }

                // 结束帧的 AVPlayerLayer 可能清空为黑色。先盖上 poster，再等待 seek
                // 真正完成后派发切换事件；不能在异步 seek 发起后立即暂停。
                // 同一文件共享播放时，所有引用屏会同时到达结尾；先给每屏盖图，
                // 独立调度模式再分别派发切换，不能只处理 observer 的持有屏。
                for attachedScreenID in attachedOnEndScreenIDs {
                    self.showPosterImage(for: attachedScreenID)
                }
                player.pause()
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
                    guard let player else { return }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        let liveScreenIDs = self.screenIDsReferencingPlayer(player)
                            .filter(self.onEndModeScreens.contains)
                        guard !liveScreenIDs.isEmpty else { return }
                        player.pause()
                        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
                        // 全局同步只需要一个逻辑事件；独立调度则每个引用屏都要收到事件。
                        let notificationScreenIDs = WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled
                            ? Array(liveScreenIDs.prefix(1))
                            : liveScreenIDs
                        for liveScreenID in notificationScreenIDs {
                            DistributedNotificationCenter.default().postNotificationName(
                                notificationName,
                                object: nil,
                                userInfo: ["screenID": liveScreenID],
                                deliverImmediately: true
                            )
                        }
                    }
                }
            }
        }
        playbackEndObservers[screenID] = observer
    }

    private func teardownAllWindows(preserveDisplaySwitchGate: Bool = false) {
        capturePlaybackPositions()
        cancelSavedPlaybackPositionRestore()
        cancelPendingGlobalVideoTransition(reason: "teardownAllWindows")
        // 0. 取消上一次未执行的延迟释放，避免快速切换时多组 AVPlayer 并发驻留
        pendingPlayerCleanups.cancelAll()
        pendingWindowCleanups.cancelAll()
        if !preserveDisplaySwitchGate {
            displaySwitchReleaseWorkItem?.cancel()
            displaySwitchReleaseWorkItem = nil
            activeDisplaySwitchScreenID = nil
            pendingDisplaySwitches.removeAll()
        }
        // 清理启动淡入相关的 observer 和超时
        playerItemObservers.values.forEach { $0.invalidate() }
        playerItemObservers.removeAll()
        playerItemObserverTokens.removeAll()
        fadeInTimeouts.values.forEach { $0.cancel() }
        fadeInTimeouts.removeAll()
        // 清理播放结束观察者
        for observer in playbackEndObservers.values {
            NotificationCenter.default.removeObserver(observer)
        }
        playbackEndObservers.removeAll()
        onEndModeScreens.removeAll()
        pendingCrossTypeVideoScreenIDs.removeAll()
        presentedVideoScreenIDs.removeAll()

        // 1. 先断开所有 playerLayer 与 player 的关联，避免渲染层持有已释放的 player
        for window in windows.values {
            if let contentView = window.contentView as? WallpaperVideoContainerView {
                contentView.cancelPlayerTransitionIfNeeded()
                contentView.attachPlayer(nil)
            }
        }

        // 2. 停止 looper
        for looper in loopers.values {
            looper.disableLooping()
        }
        loopers.removeAll()

        // 3. 暂停 player 并清空 items（按实例去重：共享解码时多屏指向同一 AVQueuePlayer）
        // ⚠️ 关键：不要立即释放 player！
        // macOS 26.5 beta 的 MediaToolbox 中 FigNotificationCenterRemoveWeakListener
        // 在后台线程异步清理 AVPlayerItem 的通知监听器，如果 player 在此期间被释放，
        // 后台线程访问已释放对象 → 主线程 autorelease pool drain 时 objc_release 已死对象 → SIGSEGV
        // 修复：先暂停+清空，然后延迟释放，让后台清理完成
        var uniquePlayers: [AVQueuePlayer] = []
        var seenPlayerIDs = Set<ObjectIdentifier>()
        for player in players.values {
            let id = ObjectIdentifier(player)
            guard seenPlayerIDs.insert(id).inserted else { continue }
            uniquePlayers.append(player)
        }
        for player in transitionRetainedPlayers.values {
            let id = ObjectIdentifier(player)
            guard seenPlayerIDs.insert(id).inserted else { continue }
            uniquePlayers.append(player)
        }
        for player in uniquePlayers {
            // layer 已在上方断开；这里再清 looper 队列与 currentItem。
            player.pause()
            player.rate = 0
            player.removeAllItems()
            player.replaceCurrentItem(with: nil)
            playerLeakAuditEntries.removeValue(forKey: ObjectIdentifier(player))
        }
        players.removeAll()
        transitionRetainedPlayers.removeAll()
        transitionRetainedPlayerOwners.removeAll()
        transitionRetentionTokens.removeAll()
        transitionRetentionStartedAt.removeAll()
        sharedFollowerAttachmentTasks.values.forEach { $0.cancel() }
        sharedFollowerAttachmentTasks.removeAll()
        pendingSharedFollowerScreenIDsByPlayerID.removeAll()
        anchoredVideoPathByPlayerID.removeAll()
        sourceVideoItemByPlayerID.removeAll()
        screenTransitionSourceRollbacks.removeAll()
        sharedVideoLooper?.disableLooping()
        sharedVideoLooper = nil
        sharedVideoItem = nil
        sharedVideoPlayer = nil
        usesSharedVideoDecoder = false
        videoSizes.removeAll()
        clearVideoLetterboxState()
        clearFrameInterpolationState()

        // 延迟释放 player，让 MediaToolbox 后台线程完成 FigNotificationCenter 清理。
        // 延迟完成后必须移除 work item，否则闭包会继续持有旧 player。
        retainPlayersTemporarily(uniquePlayers)

        // 4. 关闭窗口
        // ⚠️ macOS 26.5 beta 会为 orderOut/close 自动创建 _NSWindowTransformAnimation 退出动画
        // 这些动画对象被 autoreleased，如果窗口在动画完成前被释放 → 动画对象引用悬垂指针
        // → CA::Transaction::commit 时 autorelease pool drain → objc_release 已死对象 → SIGSEGV
        // 修复：先将窗口从屏幕移除 + 清空内容，然后延迟释放窗口（同 player 策略）
        let windowsToDelay = windows.values.map { $0 }
        for window in windowsToDelay {
            window.contentView = nil
            window.orderOut(nil)
        }
        windows.removeAll()
        windowFingerprintByScreenID.removeAll()

        // 延迟释放窗口，让 AppKit 的 _NSWindowTransformAnimation 退出动画完成。
        // 延迟完成后必须移除 work item，否则闭包会继续持有旧 window。
        retainWindowsTemporarily(windowsToDelay)

        stopPlayerLeakAuditTimerIfIdle()

        lastAppliedScreenConfigurations.removeAll()
    }

    // MARK: - 播放进度记忆（App/Helper 重启后从上次进度继续，而不是从 0 重放）


    /// 懒加载历史进度。不得在 init 读 UserDefaults（macOS 26 _CFXPreferences 崩溃），统一走这里。
    private func ensureResumePositionsLoaded() {
        guard !resumePositionsLoaded else { return }
        resumePositionsLoaded = true
        resumePositions = defaults.dictionary(forKey: resumePositionsKey) as? [String: Double] ?? [:]
    }

    /// 采样所有在播播放器的时间轴，按文件路径合并进进度表；有变化才写盘。
    /// players 已全部拆除时只停表不写盘（最终值已在 teardown 前采过），避免空表覆盖历史。
    private func capturePlaybackPositions() {
        ensureResumePositionsLoaded()
        guard !players.isEmpty else {
            invalidateResumePositionTimer()
            return
        }
        var changed = false
        for (_, player) in players {
            // 文件锚点不受 Looper 的 currentItem 空窗影响；多屏共享只采一次。
            guard let path = anchoredVideoPath(for: player),
                  VideoPlaybackResumePolicy.isPlaybackActive(
                    onEndModeScreens: onEndModeScreens,
                    screenIDs: screenIDsReferencingPlayer(player)
                  ) else { continue }
            let seconds = player.currentTime().seconds
            guard let position = VideoPlaybackResumePolicy.validPosition(seconds) else { continue }
            let key = path
            if abs((resumePositions[key] ?? -1) - seconds) > 0.1 {
                resumePositions[key] = position
                changed = true
            }
        }
        if resumePositions.count > 64 {
            // 防止历史文件无限堆积：只保留当前目标视频的进度。
            let activePaths = Set(
                (Array(videoURLByScreen.values)
                    + Array(videoURLByScreenFingerprint.values)
                    + [currentVideoURL].compactMap { $0 })
                    .map { $0.standardizedFileURL.path }
            )
            resumePositions = VideoPlaybackResumePolicy.pruning(
                resumePositions,
                activePaths: activePaths
            )
            changed = true
        }
        if changed {
            defaults.set(resumePositions, forKey: resumePositionsKey)
        }
    }

    private func ensureResumePositionTimer() {
        guard resumePositionTimer == nil, !isTerminating else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.capturePlaybackPositions()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        resumePositionTimer = timer
    }

    private func invalidateResumePositionTimer() {
        resumePositionTimer?.invalidate()
        resumePositionTimer = nil
    }

    /// 启动恢复：各视频管线定位到上次退出时的有效位置。
    /// 仅本函数调用；手动重选、轮换和渲染后端切换不擅自改变起始位置。
    /// 外置视频/wgpu 没有对应 seek 通道，本次只覆盖 Helper 内置 AVQueuePlayer。
    private func applySavedPlaybackPositions() {
        guard !externalRenderingActive, !isTerminating, !Task.isCancelled else { return }
        ensureResumePositionsLoaded()
        guard !resumePositions.isEmpty else { return }
        var seenPlayerIDs = Set<ObjectIdentifier>()
        for (screenID, player) in players {
            let playerID = ObjectIdentifier(player)
            guard seenPlayerIDs.insert(playerID).inserted else { continue }
            cancelSavedPlaybackPositionRestore(for: player)
            guard let path = anchoredVideoPath(for: player),
                  let saved = VideoPlaybackResumePolicy.validPosition(resumePositions[path]) else { continue }
            // 已处于首帧/循环末端的位置不应在下次启动时先跳回片尾再重循环。
            if VideoPlaybackResumePolicy.isNearEnd(
                saved,
                duration: (player.currentItem ?? player.items().first)?.asset.duration.seconds
            ) {
                continue
            }
            let owners = screenIDsReferencingPlayer(player).sorted()
            guard VideoPlaybackResumePolicy.isPlaybackActive(
                onEndModeScreens: onEndModeScreens,
                screenIDs: owners
            ) else { continue }
            let token = UUID()
            pendingPlaybackResumes[playerID] = PendingPlaybackResume(token: token, path: path)
            let task = Task { @MainActor [weak self, weak player] in
                defer {
                    if let self {
                        self.finishSavedPlaybackPositionRestore(for: player, token: token)
                    }
                }
                guard let self, let player else { return }
                let isCurrent = {
                    self.players[screenID] === player
                        && self.anchoredVideoPath(for: player) == path
                        && self.pendingPlaybackResumes[playerID]?.token == token
                        && !Task.isCancelled
                }
                guard isCurrent() else { return }
                // Looper 可能晚一拍才把副本放进队列。此期间预热由 pending 状态
                // 保持静音暂停，不能先播 0 再 seek。超时让位并留下可排障日志。
                let itemDeadline = Date().addingTimeInterval(12)
                while player.currentItem == nil, player.items().isEmpty,
                      Date() < itemDeadline {
                    guard isCurrent() else { return }
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
                guard isCurrent(), let item = player.currentItem ?? player.items().first else {
                    AppLogger.error(.wallpaper, "视频恢复定位跳过：等待播放项超时", metadata: [
                        "video": URL(fileURLWithPath: path).lastPathComponent
                    ])
                    return
                }
                var target = saved
                if let duration = try? await item.asset.load(.duration).seconds {
                    guard isCurrent() else { return }
                    // 时长不可信时仍使用有限秒数；不能将 indefinite/NaN 交给 clamp/seek。
                    target = VideoPlaybackResumePolicy.clampedPosition(saved, duration: duration)
                }
                guard isCurrent() else { return }
                if target <= 1 {
                    AppLogger.error(.wallpaper, "视频已到循环末端，重启后从头播放", metadata: [
                        "video": URL(fileURLWithPath: path).lastPathComponent
                    ])
                    return
                }
                player.pause()
                player.rate = 0
                let finished = await player.seek(
                    to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
                guard isCurrent() else { return }
                guard finished else {
                    AppLogger.error(.wallpaper, "视频恢复定位未完成", metadata: [
                        "video": URL(fileURLWithPath: path).lastPathComponent
                    ])
                    return
                }
                // 只写恢复成功后的值，避免尚未定位时预热回调又把 0 写成进度。
                self.resumePositions[path] = target
                self.defaults.set(self.resumePositions, forKey: self.resumePositionsKey)
                AppLogger.error(.wallpaper, "视频恢复定位到上次播放进度", metadata: [
                    "screenID": screenID,
                    "owners": owners.joined(separator: ","),
                    "video": URL(fileURLWithPath: path).lastPathComponent,
                    "positionSeconds": String(format: "%.2f", target)
                ])
                // defer 统一解除恢复闸门，并按此刻的暂停原因决定是否继续播放。
            }
            pendingPlaybackResumes[playerID]?.task = task
        }
    }

    private func finishSavedPlaybackPositionRestore(for player: AVQueuePlayer?, token: UUID) {
        guard let player else { return }
        let playerID = ObjectIdentifier(player)
        guard pendingPlaybackResumes[playerID]?.token == token else { return }
        pendingPlaybackResumes.removeValue(forKey: playerID)
        // seek 失败/等待超时也必须回到正常预热后的播放状态，不能永远停在 poster。
        // 取消任务时已先删除 token，因此这里不会误恢复被换掉的旧播放器。
        let owners = screenIDsReferencingPlayer(player)
        guard let playableOwner = owners.first(where: shouldPlayNativeVideo(for:)) else { return }
        playWallpaperPlayer(player, screenID: playableOwner)
        for owner in owners where shouldPlayNativeVideo(for: owner) {
            hidePosterImage(for: owner)
        }
    }

    private func cancelSavedPlaybackPositionRestore(for player: AVQueuePlayer) {
        let playerID = ObjectIdentifier(player)
        pendingPlaybackResumes.removeValue(forKey: playerID)?.task?.cancel()
    }

    private func cancelSavedPlaybackPositionRestore() {
        let tasks = pendingPlaybackResumes.values.compactMap(\.task)
        pendingPlaybackResumes.removeAll()
        tasks.forEach { $0.cancel() }
    }

    private func persistState() {
        guard hasActiveVideoWallpaper else { return }
        ensureResumePositionTimer()

        let globalFileURL = currentVideoURL?.absoluteString
            ?? videoURLByScreen.values.first?.absoluteString
            ?? videoURLByScreenFingerprint.values.first?.absoluteString
            ?? ""

        let state = SavedVideoWallpaperState(
            fileURL: globalFileURL,
            posterURL: currentPosterURL?.absoluteString,
            isMuted: isMuted,
            isPaused: userRequestedPause,
            volume: volume,
            volumeByScreen: volumeByScreen.isEmpty ? nil : volumeByScreen,
            volumeByScreenFingerprint: volumeByScreenFingerprint.isEmpty ? nil : volumeByScreenFingerprint,
            usesSharedVideoDecoder: usesSharedVideoDecoder,
            videoScreenIDs: videoTargetScreenIDs.isEmpty ? nil : videoTargetScreenIDs.sorted(),
            videoScreenFingerprints: videoTargetScreenFingerprints.isEmpty ? nil : videoTargetScreenFingerprints.sorted(),
            videoURLs: videoURLByScreen.isEmpty ? nil : videoURLByScreen.mapValues { $0.absoluteString },
            videoURLsByFingerprint: videoURLByScreenFingerprint.isEmpty ? nil : videoURLByScreenFingerprint.mapValues { $0.absoluteString },
            posterURLs: posterURLByScreen.isEmpty ? nil : posterURLByScreen.mapValues { $0.absoluteString },
            posterURLsByFingerprint: posterURLByScreenFingerprint.isEmpty ? nil : posterURLByScreenFingerprint.mapValues { $0.absoluteString }
        )

        if let encoded = try? JSONEncoder().encode(state) {
            defaults.set(encoded, forKey: stateKey)
        }
    }

    // MARK: - 预览图管理

    /// 显示预览图（用于锁屏、播完即换结束帧覆盖等）。
    /// 本地 fileURL 优先同步加载，避免结束瞬间 AVPlayerLayer 清空时露出桌面。
    private func showPosterImage(for screenID: String) {
        guard let posterURL = posterURLByScreen[screenID]
            ?? NSScreen.screens.first(where: {
                $0.wallpaperScreenIdentifier == screenID
            }).flatMap(posterURL(for:)) else { return }

        if externalRenderingActive {
            guard NSScreen.screens.contains(where: {
                $0.wallpaperScreenIdentifier == screenID
            }) else {
                return
            }

            let showLocalPoster: (URL) -> Void = { [weak self] localURL in
                guard let self,
                      self.externalRenderingActive,
                      let currentScreen = NSScreen.screens.first(where: {
                          $0.wallpaperScreenIdentifier == screenID
                      }),
                      self.posterURL(for: currentScreen)?.standardizedFileURL
                          == posterURL.standardizedFileURL,
                      let currentIndex = self.externalScreenIndex(for: currentScreen) else {
                    return
                }
                self.externalRenderer.sendCommandFireAndForget(
                    .showPoster(screen: currentIndex, path: localURL.path),
                )
            }

            if posterURL.isFileURL, FileManager.default.fileExists(atPath: posterURL.path) {
                showLocalPoster(posterURL)
            } else {
                Task { @MainActor [weak self] in
                    guard let self,
                          let localURL = await self.materializeExternalPoster(
                              posterURL,
                              screenID: screenID
                          ) else { return }
                    showLocalPoster(localURL)
                }
            }
            return
        }

        guard let window = windows[screenID],
              let containerView = window.contentView as? WallpaperVideoContainerView else { return }

        // 如果已经显示了预览图，不再重复加载
        guard !containerView.isShowingPoster else { return }

        let token = UUID()
        posterDisplayTokens[screenID] = token

        if let cached = loadPosterImageSync(from: posterURL) {
            guard posterDisplayTokens[screenID] == token,
                  windows[screenID]?.contentView === containerView else {
                return
            }
            containerView.showPoster(cached)
            return
        }

        // 非本地 / 同步失败时再异步兜底
        Task { [weak self, weak containerView] in
            guard let self,
                  let image = await self.loadPosterImage(from: posterURL),
                  self.posterDisplayTokens[screenID] == token,
                  let containerView,
                  self.windows[screenID]?.contentView === containerView else {
                return
            }
            containerView.showPoster(image)
        }
    }

    /// 隐藏预览图
    private func hidePosterImage(for screenID: String) {
        guard !nativePlaybackInterrupted else { return }
        if externalRenderingActive {
            guard !externalPendingCommitScreenIDs.contains(screenID),
                  !externalIsPaused(screenID: screenID),
                  let screen = NSScreen.screens.first(where: {
                      $0.wallpaperScreenIdentifier == screenID
                  }),
                  let screenIndex = externalScreenIndex(for: screen) else {
                return
            }
            externalRenderer.sendCommandFireAndForget(
                .hidePoster(screen: screenIndex)
            )
            return
        }

        invalidatePosterDisplay(for: screenID)
        guard let window = windows[screenID],
              let containerView = window.contentView as? WallpaperVideoContainerView else { return }

        containerView.hidePoster()
    }

    private func invalidatePosterDisplay(for screenID: String) {
        posterDisplayTokens[screenID] = UUID()
    }

    /// 同步读取本地 poster（fileURL）。失败返回 nil，由调用方决定是否异步回退。
    private func posterCacheKey(for url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
    }

    private func loadPosterImageSync(from url: URL) -> NSImage? {
        let cacheKey = posterCacheKey(for: url)
        if let cached = posterImageCache[cacheKey] {
            posterCacheBudget.touch(cacheKey)
            return cached
        }
        guard url.isFileURL else { return nil }
        guard let decoded = decodePosterImage(from: url) else { return nil }
        cachePosterImage(decoded.image, decodedBytes: decoded.bytes, for: cacheKey)
        return decoded.image
    }

    private func cachePosterImage(_ image: NSImage, decodedBytes: Int, for cacheKey: String) {
        posterImageCache[cacheKey] = image
        for key in posterCacheBudget.insert(cacheKey, decodedBytes: decodedBytes) {
            posterImageCache.removeValue(forKey: key)
        }
    }

    private func decodePosterImage(from url: URL) -> (image: NSImage, bytes: Int)? {
        guard url.isFileURL,
              let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              fileSize > 0, fileSize <= VideoPosterCacheBudget.maximumSourceBytes,
              let source = CGImageSourceCreateWithURL(
                url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: VideoPosterCacheBudget.maximumDimension,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldAllowFloat: false,
              ] as CFDictionary),
              let bytes = VideoPosterCacheBudget.decodedByteCount(
                bytesPerRow: image.bytesPerRow, height: image.height
              ) else { return nil }
        return (NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height))), bytes)
    }

    /// 从 URL 加载预览图
    private func loadPosterImage(from url: URL) async -> NSImage? {
        if let cached = loadPosterImageSync(from: url) {
            return cached
        }
        guard !url.isFileURL else { return nil }
        do {
            // A download file avoids first retaining the whole compressed image
            // in RAM. ImageIO samples that file directly into the bounded poster.
            let (downloadedURL, _) = try await URLSession.shared.download(from: url)
            defer { try? FileManager.default.removeItem(at: downloadedURL) }
            guard !Task.isCancelled, let decoded = decodePosterImage(from: downloadedURL) else { return nil }
            cachePosterImage(decoded.image, decodedBytes: decoded.bytes, for: posterCacheKey(for: url))
            return decoded.image
        } catch {
            print("[VideoWallpaperManager] Failed to load poster image: \(error)")
            return nil
        }
    }
}

private struct SavedVideoWallpaperState: Codable {
    let fileURL: String
    let posterURL: String?
    let isMuted: Bool
    let isPaused: Bool
    let volume: Double?
    /// 每个屏幕的独立音量；旧版持久化无此字段
    let volumeByScreen: [String: Double]?
    /// 每个物理显示器指纹的独立音量；用于 screenID 重连变化恢复
    let volumeByScreenFingerprint: [String: Double]?
    /// 显式全局共享解码模式；旧版无此字段时按 false 恢复。
    let usesSharedVideoDecoder: Bool?
    /// 应显示 MP4 的屏幕 ID；旧版持久化无此字段时表示「当时逻辑等价于全部屏幕」
    let videoScreenIDs: [String]?
    /// 应显示 MP4 的物理显示器指纹；用于外接屏重连后找回目标屏
    let videoScreenFingerprints: [String]?
    /// 每个屏幕的独立视频文件；旧版持久化无此字段时回退到全局 fileURL
    let videoURLs: [String: String]?
    /// 每个物理显示器指纹对应的视频文件；用于 screenID 重连变化恢复
    let videoURLsByFingerprint: [String: String]?
    /// 每个屏幕的独立 poster；旧版持久化无此字段（兼容旧数据时回退到全局 posterURL）
    let posterURLs: [String: String]?
    /// 每个物理显示器指纹的独立 poster；用于 screenID 重连变化恢复
    let posterURLsByFingerprint: [String: String]?

    var hasExplicitScreenTargets: Bool {
        !(videoScreenIDs?.isEmpty ?? true) || !(videoScreenFingerprints?.isEmpty ?? true)
    }

    // 兼容旧版解码（posterURLs 可能不存在）
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileURL = try container.decode(String.self, forKey: .fileURL)
        posterURL = try container.decodeIfPresent(String.self, forKey: .posterURL)
        isMuted = try container.decode(Bool.self, forKey: .isMuted)
        isPaused = try container.decode(Bool.self, forKey: .isPaused)
        volume = try container.decodeIfPresent(Double.self, forKey: .volume)
        volumeByScreen = try container.decodeIfPresent([String: Double].self, forKey: .volumeByScreen)
        volumeByScreenFingerprint = try container.decodeIfPresent([String: Double].self, forKey: .volumeByScreenFingerprint)
        usesSharedVideoDecoder = try container.decodeIfPresent(Bool.self, forKey: .usesSharedVideoDecoder)
        videoScreenIDs = try container.decodeIfPresent([String].self, forKey: .videoScreenIDs)
        videoScreenFingerprints = try container.decodeIfPresent([String].self, forKey: .videoScreenFingerprints)
        videoURLs = try container.decodeIfPresent([String: String].self, forKey: .videoURLs)
        videoURLsByFingerprint = try container.decodeIfPresent([String: String].self, forKey: .videoURLsByFingerprint)
        posterURLs = try container.decodeIfPresent([String: String].self, forKey: .posterURLs)
        posterURLsByFingerprint = try container.decodeIfPresent([String: String].self, forKey: .posterURLsByFingerprint)
    }

    init(
        fileURL: String,
        posterURL: String?,
        isMuted: Bool,
        isPaused: Bool,
        volume: Double?,
        volumeByScreen: [String: Double]?,
        volumeByScreenFingerprint: [String: Double]?,
        usesSharedVideoDecoder: Bool? = nil,
        videoScreenIDs: [String]?,
        videoScreenFingerprints: [String]?,
        videoURLs: [String: String]? = nil,
        videoURLsByFingerprint: [String: String]? = nil,
        posterURLs: [String: String]? = nil,
        posterURLsByFingerprint: [String: String]? = nil
    ) {
        self.fileURL = fileURL
        self.posterURL = posterURL
        self.isMuted = isMuted
        self.isPaused = isPaused
        self.volume = volume
        self.volumeByScreen = volumeByScreen
        self.volumeByScreenFingerprint = volumeByScreenFingerprint
        self.usesSharedVideoDecoder = usesSharedVideoDecoder
        self.videoScreenIDs = videoScreenIDs
        self.videoScreenFingerprints = videoScreenFingerprints
        self.videoURLs = videoURLs
        self.videoURLsByFingerprint = videoURLsByFingerprint
        self.posterURLs = posterURLs
        self.posterURLsByFingerprint = posterURLsByFingerprint
    }

    enum CodingKeys: String, CodingKey {
        case fileURL, posterURL, isMuted, isPaused, volume
        case volumeByScreen, volumeByScreenFingerprint
        case usesSharedVideoDecoder
        case videoScreenIDs, videoScreenFingerprints
        case videoURLs, videoURLsByFingerprint
        case posterURLs, posterURLsByFingerprint
    }
}

private final class WallpaperVideoWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct VideoLetterboxCrop {
    let cropRect: UnitRect
    let horizontalBlackRatio: Double
    let verticalBlackRatio: Double

    /// 去黑边的额外放大倍率。上下黑边按行数占比算，左右黑边按列数占比算。
    var zoomMultiplier: Double {
        let dominantRatio = max(horizontalBlackRatio, verticalBlackRatio)
        guard dominantRatio > 0, dominantRatio < 1 else { return 1 }
        return 1.0 / (1.0 - dominantRatio)
    }
}

/// 跨类型壁纸切换及 Scene renderer 替换时的宿主提交协调器。
///
/// 新内容必须先完成准备。提交时使用旧桌面快照覆盖 teardown 空档，
/// 再淡出快照露出新内容，既避免黑场也保留跨类型转场的连续感。
@MainActor
final class WallpaperCrossTypeTransitionCoordinator {
    static let shared = WallpaperCrossTypeTransitionCoordinator()

    struct RequestToken: Sendable {
        let generationsByScreen: [String: UInt64]
    }

    private var transitionOwnership = WallpaperTransitionOwnership()
    private var snapshotWindowsByScreen: [String: NSWindow] = [:]
    private let crossTypeFadeDuration: TimeInterval = 0.28

    private init() {}

    func beginRequest(on screens: [NSScreen]) -> RequestToken {
        let screenIDs = Set(screens.map(\.wallpaperScreenIdentifier))
        for screenID in screenIDs { removeSnapshotWindow(for: screenID) }
        return RequestToken(generationsByScreen: transitionOwnership.begin(screenIDs: screenIDs))
    }

    func invalidatePendingRequests(on screens: [NSScreen]) {
        _ = beginRequest(on: screens)
    }

    func generation(for screenID: String) -> UInt64 {
        transitionOwnership.generation(for: screenID)
    }

    func isCurrent(_ token: RequestToken) -> Bool {
        isCurrent(generations: token.generationsByScreen)
    }

    func isCurrent(_ token: RequestToken, on screen: NSScreen) -> Bool {
        isCurrent(token, screenID: screen.wallpaperScreenIdentifier)
    }

    func isCurrent(_ token: RequestToken, screenID: String) -> Bool {
        transitionOwnership.isCurrent(token.generationsByScreen, screenID: screenID)
    }

    func token(for generations: [String: UInt64]) -> RequestToken? {
        guard !generations.isEmpty, transitionOwnership.isCurrent(generations) else { return nil }
        return RequestToken(generationsByScreen: generations)
    }

    func request(_ token: RequestToken, for screen: NSScreen) -> RequestToken? {
        let id = screen.wallpaperScreenIdentifier
        guard isCurrent(token, screenID: id), let generation = token.generationsByScreen[id] else { return nil }
        return RequestToken(generationsByScreen: [id: generation])
    }

    func subset(_ token: RequestToken, screens: [NSScreen]) -> RequestToken? {
        var generations: [String: UInt64] = [:]
        for screen in screens {
            let id = screen.wallpaperScreenIdentifier
            guard let generation = token.generationsByScreen[id],
                  transitionOwnership.isCurrent([id: generation]) else { return nil }
            generations[id] = generation
        }
        return generations.isEmpty ? nil : RequestToken(generationsByScreen: generations)
    }

    func commitPreparedContent(
        on screens: [NSScreen],
        requestToken: RequestToken? = nil,
        snapshotFallback: (@MainActor (NSScreen) -> NSImage?)? = nil,
        revealPreparedContent: (@MainActor () async -> Void)? = nil,
        teardownOldContent: @MainActor () async -> Void
    ) async {
        guard BackgroundRuntimeRole.allowsDesktopRendering else {
            await teardownOldContent()
            return
        }
        let transitionStartedAt = Date()
        let uniqueScreens = Dictionary(
            screens.map { ($0.wallpaperScreenIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !uniqueScreens.isEmpty else {
            await teardownOldContent()
            return
        }

        let activeToken = requestToken ?? beginRequest(on: Array(uniqueScreens.values))
        guard isCurrent(activeToken) else { return }
        let generations = activeToken.generationsByScreen
        guard Set(generations.keys) == Set(uniqueScreens.keys) else { return }
        var snapshots: [String: NSWindow] = [:]
        for (screenID, screen) in uniqueScreens {
            removeSnapshotWindow(for: screenID)
            let snapshot = captureDesktopSnapshot(for: screen)
                ?? snapshotFallback?(screen)
            if let snapshot {
                let window = makeSnapshotWindow(for: screen, image: snapshot)
                snapshotWindowsByScreen[screenID] = window
                snapshots[screenID] = window
                window.orderFrontRegardless()
                window.displayIfNeeded()
            }
        }

        guard isCurrent(generations: generations) else {
            removeMatchingSnapshotWindows(snapshots)
            return
        }
        // Reveal the prepared replacement while the old desktop content (or
        // its captured snapshot) still covers it. This avoids a black
        // compositor frame even when desktop screenshot permission is absent.
        if let revealPreparedContent {
            await revealPreparedContent()
        }

        guard isCurrent(generations: generations) else {
            removeMatchingSnapshotWindows(snapshots)
            return
        }
        if snapshots.isEmpty {
            // 无快照遮罩（未授予屏幕录制权限且无 fallback）：拆除旧内容
            // 期间唯一遮蔽是新窗口本身，必须确保揭示帧已真正合成上屏。
            AppLogger.debug(.wallpaper, "跨类型切换无快照遮罩，依赖新内容先行覆盖", metadata: [
                "screens": uniqueScreens.keys.sorted().joined(separator: ",")
            ])
        }
        // 等待合成器把揭示帧真正呈现出来再拆除旧内容，
        // 否则旧窗口先消失的瞬间会露出黑帧（teardown 可达 1s+）。
        CATransaction.flush()
        CFRunLoopWakeUp(CFRunLoopGetMain())
        try? await Task.sleep(nanoseconds: 80_000_000)

        guard isCurrent(generations: generations) else {
            removeMatchingSnapshotWindows(snapshots)
            return
        }
        let teardownStartedAt = Date()
        await teardownOldContent()

        guard isCurrent(generations: generations) else {
            removeMatchingSnapshotWindows(snapshots)
            return
        }
        // 新内容已在提交前就绪。快照保持旧画面直到同级 desktop window 完成
        // orderFront/orderOut，再通过独立 CA 动画淡出。
        CATransaction.flush()
        CFRunLoopWakeUp(CFRunLoopGetMain())
        await Task.yield()
        fadeOutSnapshotWindows(Array(snapshots.values), duration: crossTypeFadeDuration)
        try? await Task.sleep(nanoseconds: UInt64(crossTypeFadeDuration * 1_000_000_000))

        guard isCurrent(generations: generations) else {
            removeMatchingSnapshotWindows(snapshots)
            return
        }
        removeMatchingSnapshotWindows(snapshots)
        AppLogger.debug(.wallpaper, "Cross-type wallpaper crossfade completed", metadata: [
            "screens": uniqueScreens.keys.sorted().joined(separator: ","),
            "snapshotScreens": snapshots.keys.sorted().joined(separator: ","),
            "teardownMS": Int(Date().timeIntervalSince(teardownStartedAt) * 1_000),
            "totalMS": Int(Date().timeIntervalSince(transitionStartedAt) * 1_000)
        ])
    }

    private func isCurrent(generations: [String: UInt64]) -> Bool {
        transitionOwnership.isCurrent(generations)
    }

    /// 仅在已有屏幕录制权限时捕获；不主动请求权限，拿不到快照就降级为无黑场直切。
    private func captureDesktopSnapshot(for screen: NSScreen) -> NSImage? {
        guard CGPreflightScreenCaptureAccess(),
              let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
              ] as? NSNumber else {
            return nil
        }
        let displayBounds = CGDisplayBounds(number.uint32Value)
        guard let image = CGWindowListCreateImage(
            displayBounds,
            .optionOnScreenOnly,
            kCGNullWindowID,
            [.boundsIgnoreFraming, .bestResolution]
        ) else {
            return nil
        }
        return NSImage(cgImage: image, size: screen.frame.size)
    }

    private func makeSnapshotWindow(for screen: NSScreen, image: NSImage) -> NSWindow {
        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.level = ImmersionModeManager.shared.isActive
            ? ImmersionModeManager.overlayWindowLevel
            : .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.setFrame(screen.frame, display: false)

        let contentView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        let imageView = NSImageView(frame: contentView.bounds)
        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageAlignment = .alignCenter
        imageView.autoresizingMask = [.width, .height]
        contentView.addSubview(imageView)
        window.contentView = contentView
        return window
    }

    private func fadeOutSnapshotWindows(_ windows: [NSWindow], duration: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for window in windows {
            guard let layer = window.contentView?.layer else { continue }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = 0
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(fade, forKey: "wallpaperCrossTypeCrossfade")
            layer.opacity = 0
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    private func removeMatchingSnapshotWindows(_ windows: [String: NSWindow]) {
        for (screenID, window) in windows {
            removeSnapshotWindow(for: screenID, ifMatching: window)
        }
    }

    private func removeSnapshotWindow(for screenID: String, ifMatching expected: NSWindow? = nil) {
        guard let window = snapshotWindowsByScreen[screenID],
              expected == nil || window === expected else { return }
        window.orderOut(nil)
        window.close()
        snapshotWindowsByScreen.removeValue(forKey: screenID)
    }

}

private enum VideoLetterboxAnalyzer {
    private static let blackLumaThreshold: UInt8 = 28
    private static let edgeBlackRatioThreshold = 0.94
    private static let maxRemovedArea = 0.20
    private static let minRemovedArea = 0.01
    private static let minPairInsetRatio = 0.012
    private static let overscanPixels = 2

    static func analyze(url: URL) async -> VideoLetterboxCrop? {
        await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero

            let duration = (try? await asset.load(.duration)) ?? .zero
            let seconds = duration.seconds.isFinite && duration.seconds > 1 ? duration.seconds : 1
            let times = [0.25, 0.5, 0.75].map {
                CMTime(seconds: max(0.1, seconds * $0), preferredTimescale: 600)
            }

            var candidates: [VideoLetterboxCrop] = []
            for time in times {
                guard !Task.isCancelled,
                      let image = try? generator.copyCGImage(at: time, actualTime: nil),
                      let rect = detectCropRect(in: image) else {
                    continue
                }
                candidates.append(rect)
            }

            guard !candidates.isEmpty else { return nil }
            if candidates.count == 1 { return candidates[0] }
            return medianRect(candidates)
        }.value
    }

    private static func detectCropRect(in image: CGImage) -> VideoLetterboxCrop? {
        let width = image.width
        let height = image.height
        guard width > 16, height > 16 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let didDraw = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard didDraw else { return nil }

        let top = edgeInset(limit: height / 2) { y in
            blackRatioInRow(y, width: width, bytesPerRow: bytesPerRow, pixels: pixels)
        }
        let bottom = edgeInset(limit: height / 2) { offset in
            blackRatioInRow(height - 1 - offset, width: width, bytesPerRow: bytesPerRow, pixels: pixels)
        }
        let left = edgeInset(limit: width / 2) { x in
            blackRatioInColumn(x, height: height, bytesPerRow: bytesPerRow, pixels: pixels)
        }
        let right = edgeInset(limit: width / 2) { offset in
            blackRatioInColumn(width - 1 - offset, height: height, bytesPerRow: bytesPerRow, pixels: pixels)
        }

        let horizontalPair = Double(top + bottom) / Double(height) >= minPairInsetRatio
            && top > 0 && bottom > 0
        let verticalPair = Double(left + right) / Double(width) >= minPairInsetRatio
            && left > 0 && right > 0

        guard horizontalPair || verticalPair else { return nil }

        let rawCropTop = horizontalPair ? top : 0
        let rawCropBottom = horizontalPair ? bottom : 0
        let rawCropLeft = verticalPair ? left : 0
        let rawCropRight = verticalPair ? right : 0

        let rawCropW = max(1, width - rawCropLeft - rawCropRight)
        let rawCropH = max(1, height - rawCropTop - rawCropBottom)
        let removedArea = 1.0 - (Double(rawCropW * rawCropH) / Double(width * height))
        guard removedArea >= minRemovedArea, removedArea <= maxRemovedArea else { return nil }

        let cropTop = horizontalPair ? min(height - 1, rawCropTop + overscanPixels) : 0
        let cropBottom = horizontalPair ? min(height - cropTop - 1, rawCropBottom + overscanPixels) : 0
        let cropLeft = verticalPair ? min(width - 1, rawCropLeft + overscanPixels) : 0
        let cropRight = verticalPair ? min(width - cropLeft - 1, rawCropRight + overscanPixels) : 0

        let cropW = max(1, width - cropLeft - cropRight)
        let cropH = max(1, height - cropTop - cropBottom)
        let horizontalBlackRatio = horizontalPair ? Double(rawCropTop + rawCropBottom) / Double(height) : 0
        let verticalBlackRatio = verticalPair ? Double(rawCropLeft + rawCropRight) / Double(width) : 0

        // 按黑边像素占比反推倍率：zoom = 1 / (1 - 黑边占比)。
        // cropRect 的宽/高就是该倍率的倒数；overscan 只用于多吃掉边缘 1-2 行残留黑线。
        let cropRect = UnitRect(
            x: Double(cropLeft) / Double(width),
            y: Double(cropTop) / Double(height),
            w: Double(cropW) / Double(width),
            h: Double(cropH) / Double(height)
        )

        return VideoLetterboxCrop(
            cropRect: cropRect,
            horizontalBlackRatio: horizontalBlackRatio,
            verticalBlackRatio: verticalBlackRatio
        )
    }

    private static func edgeInset(limit: Int, ratioAt: (Int) -> Double) -> Int {
        var inset = 0
        for i in 0..<limit {
            if ratioAt(i) >= edgeBlackRatioThreshold {
                inset += 1
            } else {
                break
            }
        }
        return inset
    }

    private static func blackRatioInRow(_ y: Int, width: Int, bytesPerRow: Int, pixels: [UInt8]) -> Double {
        let step = max(1, width / 360)
        var black = 0
        var total = 0
        let row = y * bytesPerRow
        var x = 0
        while x < width {
            let offset = row + x * 4
            if isBlack(r: pixels[offset], g: pixels[offset + 1], b: pixels[offset + 2]) {
                black += 1
            }
            total += 1
            x += step
        }
        return total > 0 ? Double(black) / Double(total) : 0
    }

    private static func blackRatioInColumn(_ x: Int, height: Int, bytesPerRow: Int, pixels: [UInt8]) -> Double {
        let step = max(1, height / 360)
        var black = 0
        var total = 0
        var y = 0
        while y < height {
            let offset = y * bytesPerRow + x * 4
            if isBlack(r: pixels[offset], g: pixels[offset + 1], b: pixels[offset + 2]) {
                black += 1
            }
            total += 1
            y += step
        }
        return total > 0 ? Double(black) / Double(total) : 0
    }

    private static func isBlack(r: UInt8, g: UInt8, b: UInt8) -> Bool {
        let luma = (UInt16(r) * 77 + UInt16(g) * 150 + UInt16(b) * 29) >> 8
        return luma <= blackLumaThreshold
    }

    private static func medianRect(_ crops: [VideoLetterboxCrop]) -> VideoLetterboxCrop? {
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }
        let x = median(crops.map(\.cropRect.x))
        let y = median(crops.map(\.cropRect.y))
        let w = median(crops.map(\.cropRect.w))
        let h = median(crops.map(\.cropRect.h))
        let horizontalBlackRatio = median(crops.map(\.horizontalBlackRatio))
        let verticalBlackRatio = median(crops.map(\.verticalBlackRatio))
        let removedArea = 1.0 - max(0, min(1, (1.0 - horizontalBlackRatio) * (1.0 - verticalBlackRatio)))
        guard removedArea >= minRemovedArea, removedArea <= maxRemovedArea else { return nil }
        return VideoLetterboxCrop(
            cropRect: UnitRect(x: x, y: y, w: w, h: h),
            horizontalBlackRatio: horizontalBlackRatio,
            verticalBlackRatio: verticalBlackRatio
        )
    }
}
/// One stable presentation subtree. Replication copies compositing output, never players.
/// Shared by native video and StaticCropImageView, which are in the same App/Helper targets.
@MainActor
final class WallpaperPresentationLayerTree {
    static let maximumTileCopies = 65_536

    struct Geometry {
        var viewport: CGRect
        var sourceFrame: CGRect
        var columns: Int = 1
        var rows: Int = 1
        var isTiled: Bool = false
    }

    let rootLayer = CALayer()
    let contentLayer = CALayer()
    private let verticalReplicator = CAReplicatorLayer()
    private let horizontalReplicator = CAReplicatorLayer()
    private(set) var geometry: Geometry?

    init() {
        // Keep the layer identities during tile -> non-tile, player promotion and HDR handoff.
        rootLayer.addSublayer(verticalReplicator)
        verticalReplicator.addSublayer(horizontalReplicator)
        horizontalReplicator.addSublayer(contentLayer)
        verticalReplicator.instanceCount = 1
        horizontalReplicator.instanceCount = 1
        verticalReplicator.preservesDepth = true
        horizontalReplicator.preservesDepth = true
    }

    /// Pure geometry validation runs before changing any layers, including the viewport mask.
    static func geometry(for layout: CropLayout?, in bounds: CGRect) -> Geometry? {
        guard bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { return nil }
        guard let layout else { return Geometry(viewport: bounds, sourceFrame: bounds) }
        let vp = layout.viewportRect
        let crop = layout.wallpaperCropRect
        guard [vp.x, vp.y, vp.w, vp.h, crop.x, crop.y, crop.w, crop.h].allSatisfy({ $0.isFinite }),
              vp.w > 0, vp.h > 0, crop.w > 0, crop.h > 0 else { return nil }
        let viewport = CGRect(
            x: bounds.minX + vp.x * bounds.width,
            y: bounds.minY + (1 - vp.y - vp.h) * bounds.height,
            width: vp.w * bounds.width,
            height: vp.h * bounds.height
        )
        let width = viewport.width / crop.w
        let height = viewport.height / crop.h
        var frame = CGRect(x: viewport.minX - crop.x * width,
                           y: viewport.minY - (1 - crop.y - crop.h) * height,
                           width: width, height: height)
        guard [frame.minX, frame.minY, width, height].allSatisfy({ $0.isFinite }),
              width > 0, height > 0 else { return nil }
        guard layout.isTiled else { return Geometry(viewport: viewport, sourceFrame: frame) }
        // Normalize the first instance to overlap the viewport's lower/left edge.
        // The phase and tile size remain exactly the values computed from source UV.
        let phaseX = (frame.minX - viewport.minX).truncatingRemainder(dividingBy: width)
        let phaseY = (frame.minY - viewport.minY).truncatingRemainder(dividingBy: height)
        let firstX = phaseX > 0 ? phaseX - width : phaseX
        let firstY = phaseY > 0 ? phaseY - height : phaseY
        let columns = ceil((viewport.width - firstX) / width)
        let rows = ceil((viewport.height - firstY) / height)
        let limit = Double(maximumTileCopies)
        guard columns.isFinite, rows.isFinite, columns >= 1, rows >= 1,
              columns <= limit, rows <= limit, columns * rows <= limit else { return nil }
        frame.origin = CGPoint(x: viewport.minX + firstX, y: viewport.minY + firstY)
        return Geometry(viewport: viewport, sourceFrame: frame,
                        columns: Int(columns), rows: Int(rows), isTiled: true)
    }

    func apply(_ geometry: Geometry, in bounds: CGRect) {
        self.geometry = geometry
        rootLayer.frame = bounds
        verticalReplicator.frame = bounds
        horizontalReplicator.frame = bounds
        contentLayer.frame = bounds
        horizontalReplicator.instanceCount = geometry.columns
        verticalReplicator.instanceCount = geometry.rows
        horizontalReplicator.instanceTransform = geometry.isTiled
            ? CATransform3DMakeTranslation(geometry.sourceFrame.width, 0, 0) : CATransform3DIdentity
        verticalReplicator.instanceTransform = geometry.isTiled
            ? CATransform3DMakeTranslation(0, geometry.sourceFrame.height, 0) : CATransform3DIdentity
    }

    /// CPU freeze images already contain the visible viewport, so they must bypass repetition.
    func mountFreeze(_ freeze: CALayer, isViewportSnapshot: Bool) {
        let parent = isViewportSnapshot ? rootLayer : contentLayer
        if freeze.superlayer !== parent {
            freeze.removeFromSuperlayer()
            parent.insertSublayer(freeze, at: 0)
        }
    }
}

private final class WallpaperVideoContainerView: NSView {
    private let presentationTree = WallpaperPresentationLayerTree()
    private var currentCropLayout: CropLayout?
    private var storedPosterLayer: CALayer?
    private var grainOverlayView: NSView?
    private var transitionPlayerLayer: AVPlayerLayer?
    private var playerTransitionGeneration: UInt64 = 0
    private var playerTransitionCancellation: SingleUseAction?

    /// 是否有已预热的过渡层（交叉淡入准备中/进行中）。
    /// 过渡窗口存在时不执行桌面层提交，避免"旧→新→旧→新"跳变。
    var hasPreparedPlayerTransitionInFlight: Bool { transitionPlayerLayer != nil }

    /// 实际播放视频的 AVPlayerLayer。作为容器 backing layer 的子层，
    /// 通过修改它的 frame 实现 pan/zoom 裁切（容器 backing layer masksToBounds 自然裁剪）。
    /// 交叉淡入结束时可晋升已预热的 transition layer，故为 var。
    private var avPlayerLayer = AVPlayerLayer()
    /// CPU freeze snapshots contain the visible viewport, rather than the
    /// potentially much larger layer produced by crop zoom.
    private var freezeFrameUsesViewportSnapshot = false
    /// 垫在 AVPlayerLayer 下方：当 `isReadyForDisplay == false`（looper 切 item / 解码空帧）
    /// 时用最近一帧挡住 window 纯黑底，避免桌面「暗闪一下」而 UI 窗口不受影响。
    private let freezeFrameLayer = CALayer()
    private var readyForDisplayObservation: NSKeyValueObservation?
    private var lastFreezeCaptureTime: CFTimeInterval = 0
    private let freezeCaptureMinInterval: CFTimeInterval = 0.35

    /// 上一次 layout() 后的 viewport 矩形（容器 bounds 坐标系），用于 layout 时复用。
    private var currentViewportRect: CGRect?
    /// 上一次 layout() 后的壁纸图层 frame（含 pan/zoom 偏移），用于 poster 同步。
    private var currentLayerFrame: CGRect?
    /// 上一次 layout() 后的 wallpaperCropRect（归一化），用于 layout 时复用。
    private var currentWallpaperCropRect: UnitRect?

    var isShowingPoster: Bool {
        storedPosterLayer != nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // 容器 backing layer：CALayer + masksToBounds，作为 viewport 裁剪盒
        let container = CALayer()
        container.masksToBounds = true
        layer = container
        container.addSublayer(presentationTree.rootLayer)
        if let geometry = WallpaperPresentationLayerTree.geometry(for: nil, in: bounds) {
            presentationTree.apply(geometry, in: bounds)
        }

        freezeFrameLayer.contentsGravity = .resizeAspectFill
        freezeFrameLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        freezeFrameLayer.frame = bounds
        freezeFrameLayer.isHidden = false
        presentationTree.contentLayer.addSublayer(freezeFrameLayer)

        avPlayerLayer.videoGravity = .resizeAspectFill
        avPlayerLayer.needsDisplayOnBoundsChange = true
        avPlayerLayer.backgroundColor = CGColor(gray: 0, alpha: 0)
        avPlayerLayer.frame = bounds
        presentationTree.contentLayer.addSublayer(avPlayerLayer)

        startReadyForDisplayObservation()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        readyForDisplayObservation?.invalidate()
    }

    var playerLayer: AVPlayerLayer { avPlayerLayer }

    func references(player: AVQueuePlayer) -> Bool {
        avPlayerLayer.player === player || transitionPlayerLayer?.player === player
    }

    /// 统一挂 player，并在 ready 前/空帧时用 freeze 层兜底。
    func attachPlayer(_ player: AVQueuePlayer?) {
        if avPlayerLayer.player !== player {
            avPlayerLayer.player = player
        }
        // 新 player 尚未出帧时先露 freeze（若有上一帧则更稳），避免挂载瞬间黑闪。
        if player == nil {
            freezeFrameLayer.isHidden = false
        } else if !avPlayerLayer.isReadyForDisplay {
            freezeFrameLayer.isHidden = false
        }
        // KVO 在 init 已挂上；player 替换后 status 会再推一次。
        refreshFreezeFrameVisibility()
    }

    private func startReadyForDisplayObservation() {
        readyForDisplayObservation?.invalidate()
        // KVO 回调非 MainActor：只跨隔离传递 Sendable 的 Bool（不捕获 layer），再在主 actor 上更新 UI。
        readyForDisplayObservation = avPlayerLayer.observe(
            \.isReadyForDisplay,
            options: [.initial, .new]
        ) { [weak self] _, change in
            let readyFromChange = change.newValue // Bool? 为 Sendable；.initial 时可能为 nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isReady = readyFromChange ?? self.avPlayerLayer.isReadyForDisplay
                self.handleReadyForDisplayChanged(isReady)
            }
        }
    }

    @MainActor
    private func handleReadyForDisplayChanged(_ isReady: Bool) {
        if isReady {
            captureFreezeFrameIfNeeded(force: false)
            // 延迟半帧再藏 freeze，避免 ready 瞬间 layer 仍提交空缓冲。
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.avPlayerLayer.isReadyForDisplay {
                    self.freezeFrameLayer.isHidden = true
                }
            }
        } else {
            freezeFrameLayer.isHidden = false
        }
    }

    @MainActor
    private func refreshFreezeFrameVisibility() {
        handleReadyForDisplayChanged(avPlayerLayer.isReadyForDisplay)
    }

    /// 从当前 AVPlayerLayer 抓一帧作为空帧垫层。失败时保留旧 contents。
    private func captureFreezeFrameIfNeeded(force: Bool) {
        guard avPlayerLayer.isReadyForDisplay else { return }
        let now = CACurrentMediaTime()
        if !force, now - lastFreezeCaptureTime < freezeCaptureMinInterval {
            return
        }
        lastFreezeCaptureTime = now

        let targetFrame = currentLayerFrame ?? avPlayerLayer.frame
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let sourceLayer = avPlayerLayer.presentation() ?? avPlayerLayer

        let visibleViewport = (currentViewportRect ?? bounds).intersection(bounds)
        guard !visibleViewport.isNull, !visibleViewport.isInfinite,
              targetFrame.origin.x.isFinite, targetFrame.origin.y.isFinite,
              let allocation = VideoFreezeFrameBudget.allocation(
                viewportSize: visibleViewport.size,
                backingScale: scale
              ),
              let context = CGContext(
                data: nil,
                width: allocation.pixelWidth,
                height: allocation.pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: allocation.bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return }

        // Clip and sample only pixels the user can see. Crop zoom can enlarge
        // the source layer by 16x or more; it must not enlarge this bitmap.
        context.translateBy(x: 0, y: CGFloat(allocation.pixelHeight))
        context.scaleBy(
            x: CGFloat(allocation.pixelWidth) / visibleViewport.width,
            y: -CGFloat(allocation.pixelHeight) / visibleViewport.height
        )
        if let geometry = presentationTree.geometry, geometry.isTiled {
            // Sample a single current frame, then draw its periodic texture into the
            // bounded viewport bitmap. No AVPlayer or decoder is created for any cell.
            guard let tileImage = tiledFreezeSourceImage(from: sourceLayer, frame: targetFrame,
                                                        viewport: visibleViewport, scale: scale) else { return }
            context.translateBy(x: -visibleViewport.minX, y: -visibleViewport.minY)
            context.translateBy(x: 0, y: targetFrame.minY + targetFrame.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(tileImage, in: targetFrame, byTiling: true)
        } else {
        context.translateBy(
            x: targetFrame.minX - visibleViewport.minX - sourceLayer.bounds.minX,
            y: targetFrame.minY - visibleViewport.minY - sourceLayer.bounds.minY
        )
        if let contents = sourceLayer.contents,
           CFGetTypeID(contents as AnyObject) == CGImage.typeID {
            // Existing CGImage contents can be sampled directly. AVPlayerLayer
            // render(in:) may otherwise return a black image on some systems.
            let image = contents as! CGImage
            let imageSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
            let sourceBounds = sourceLayer.bounds
            guard imageSize.width > 0, imageSize.height > 0,
                  sourceBounds.width.isFinite, sourceBounds.height.isFinite,
                  sourceBounds.width > 0, sourceBounds.height > 0 else { return }
            let fillScale = max(sourceBounds.width / imageSize.width, sourceBounds.height / imageSize.height)
            let drawSize = CGSize(width: imageSize.width * fillScale, height: imageSize.height * fillScale)
            let drawRect = avPlayerLayer.videoGravity == .resize ? sourceBounds : CGRect(
                x: sourceBounds.midX - drawSize.width / 2,
                y: sourceBounds.midY - drawSize.height / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            // CGImage drawing and CALayer rendering use opposite image Y
            // conventions. This local flip preserves the original contents.
            context.translateBy(x: 0, y: sourceBounds.minY + sourceBounds.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: drawRect)
        } else {
            sourceLayer.render(in: context)
        }
        }
        guard let cgImage = context.makeImage() else { return }
        // 全黑抓帧没有意义，丢掉以免用黑图盖住旧 freeze。
        if isMostlyBlack(cgImage) { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        freezeFrameLayer.contents = cgImage
        freezeFrameUsesViewportSnapshot = true
        freezeFrameLayer.contentsScale = CGFloat(allocation.pixelWidth) / visibleViewport.width
        freezeFrameLayer.contentsGravity = .resize
        presentationTree.mountFreeze(freezeFrameLayer, isViewportSnapshot: true)
        freezeFrameLayer.frame = visibleViewport
        CATransaction.commit()
    }

    private func tiledFreezeSourceImage(
        from sourceLayer: CALayer, frame: CGRect, viewport: CGRect, scale: CGFloat
    ) -> CGImage? {
        if let contents = sourceLayer.contents,
           CFGetTypeID(contents as AnyObject) == CGImage.typeID {
            return contents as! CGImage
        }
        // A tile may be smaller than one point. Use at least two sampling points
        // without changing its displayed dimensions, and retain the existing bitmap cap.
        let sampleSize = CGSize(width: max(2, min(frame.width, viewport.width)),
                                height: max(2, min(frame.height, viewport.height)))
        guard let allocation = VideoFreezeFrameBudget.allocation(viewportSize: sampleSize, backingScale: scale),
              sourceLayer.bounds.width > 0, sourceLayer.bounds.height > 0,
              let context = CGContext(data: nil, width: allocation.pixelWidth, height: allocation.pixelHeight,
                                      bitsPerComponent: 8, bytesPerRow: allocation.bytesPerRow,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(allocation.pixelHeight))
        context.scaleBy(x: CGFloat(allocation.pixelWidth) / sourceLayer.bounds.width,
                        y: -CGFloat(allocation.pixelHeight) / sourceLayer.bounds.height)
        context.translateBy(x: -sourceLayer.bounds.minX, y: -sourceLayer.bounds.minY)
        sourceLayer.render(in: context)
        return context.makeImage()
    }

    private func isMostlyBlack(_ image: CGImage) -> Bool {
        let width = min(image.width, 32)
        let height = min(image.height, 32)
        guard width > 0, height > 0 else { return true }
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data else { return false }
        let ptr = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var sum = 0
        let sampleCount = width * height
        var i = 0
        while i < sampleCount {
            let o = i * 4
            sum += Int(ptr[o]) + Int(ptr[o + 1]) + Int(ptr[o + 2])
            i += 1
        }
        // 平均每通道 < 6 视为黑帧
        return Double(sum) / Double(sampleCount * 3) < 6
    }

    /// Frames already encode fill/fit/stretch/center; .resize must not crop them again.
    /// The fixed subtree also covers players/posters added during an active transition.
    @discardableResult
    func applyCropLayout(_ layout: CropLayout?) -> Bool {
        let viewBounds = bounds
        guard let geometry = WallpaperPresentationLayerTree.geometry(for: layout, in: viewBounds) else {
            AppLogger.warn(.wallpaper, "Native video layout rejected: invalid geometry or tile copy budget exceeded",
                           metadata: ["maximumCopies": WallpaperPresentationLayerTree.maximumTileCopies])
            return false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let oldGeometry = presentationTree.geometry
        let sourceGeometryChanged = oldGeometry?.sourceFrame != geometry.sourceFrame
            || oldGeometry?.viewport != geometry.viewport || oldGeometry?.isTiled != geometry.isTiled
        if sourceGeometryChanged, freezeFrameUsesViewportSnapshot {
            // A viewport bitmap belongs to its old layout. A poster is source-space and
            // remains reusable; otherwise recapture after applying the new geometry.
            freezeFrameLayer.contents = storedPosterLayer?.contents
            freezeFrameUsesViewportSnapshot = false
        }
        currentCropLayout = layout
        currentViewportRect = layout == nil ? nil : geometry.viewport
        currentWallpaperCropRect = layout?.wallpaperCropRect
        currentLayerFrame = layout == nil ? nil : geometry.sourceFrame
        presentationTree.apply(geometry, in: viewBounds)
        let gravity: AVLayerVideoGravity = layout == nil ? .resizeAspectFill : .resize
        avPlayerLayer.videoGravity = gravity
        avPlayerLayer.frame = geometry.sourceFrame
        transitionPlayerLayer?.videoGravity = gravity
        transitionPlayerLayer?.frame = geometry.sourceFrame
        storedPosterLayer?.contentsGravity = layout == nil ? .resizeAspectFill : .resize
        storedPosterLayer?.frame = geometry.sourceFrame
        presentationTree.mountFreeze(freezeFrameLayer, isViewportSnapshot: freezeFrameUsesViewportSnapshot)
        freezeFrameLayer.contentsGravity = layout == nil && !freezeFrameUsesViewportSnapshot ? .resizeAspectFill : .resize
        freezeFrameLayer.frame = freezeFrameUsesViewportSnapshot
            ? geometry.viewport.intersection(viewBounds) : geometry.sourceFrame

        // Keep the mask on the backing layer: independent grain subviews are clipped too.
        let viewport = geometry.viewport
        let isFullViewport = abs(viewport.minX - viewBounds.minX) < 0.5
            && abs(viewport.minY - viewBounds.minY) < 0.5
            && abs(viewport.width - viewBounds.width) < 0.5
            && abs(viewport.height - viewBounds.height) < 0.5
        if isFullViewport {
            layer?.mask = nil
        } else {
            let mask = layer?.mask ?? CALayer()
            mask.backgroundColor = CGColor(gray: 1, alpha: 1)
            mask.frame = viewport
            layer?.mask = mask
        }
        grainOverlayView?.autoresizingMask = layout == nil ? [.width, .height] : []
        grainOverlayView?.frame = viewport
        CATransaction.commit()
        if sourceGeometryChanged { captureFreezeFrameIfNeeded(force: true) }
        return true
    }

    func cancelPlayerTransitionIfNeeded() {
        playerTransitionGeneration &+= 1
        let cancellation = playerTransitionCancellation
        playerTransitionCancellation = nil
        transitionPlayerLayer?.player = nil
        transitionPlayerLayer?.removeFromSuperlayer()
        transitionPlayerLayer = nil
        cancellation?.perform()
    }

    /// Attach an incoming shared player to an almost-transparent layer so AVFoundation
    /// actually decodes a presentable frame while the old main layer remains visible.
    @discardableResult
    func preparePlayerForCrossfade(
        _ player: AVQueuePlayer,
        onCancel: (@MainActor () -> Void)? = nil
    ) -> AVPlayerLayer {
        cancelPlayerTransitionIfNeeded()
        playerTransitionCancellation = onCancel.map { SingleUseAction($0) }
        let incoming = AVPlayerLayer(player: player)
        incoming.videoGravity = avPlayerLayer.videoGravity
        incoming.needsDisplayOnBoundsChange = true
        incoming.frame = avPlayerLayer.frame
        // A literal zero opacity layer can be culled and never become readyForDisplay.
        incoming.opacity = 0.001
        presentationTree.contentLayer.addSublayer(incoming)
        transitionPlayerLayer = incoming
        return incoming
    }

    func discardPreparedPlayerTransition() {
        cancelPlayerTransitionIfNeeded()
    }

    /// 将已经预热的图层淡入旧图层上方。提交时直接晋升同一个
    /// `AVPlayerLayer`，避免把同一 player 重新挂到新 layer 时重建输出并闪黑。
    func crossfadePreparedPlayer(
        _ newPlayer: AVQueuePlayer,
        duration: TimeInterval,
        completion: @escaping () -> Void
    ) {
        guard let incoming = transitionPlayerLayer, incoming.player === newPlayer else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            attachPlayer(newPlayer)
            CATransaction.commit()
            completion()
            return
        }

        // 保留旧帧作为 output 重绑期间的最后兜底。正常路径里旧主层会一直留在
        // incoming 下方，直到淡入结束，因此不会露出 window 的黑色底图。
        captureFreezeFrameIfNeeded(force: true)

        var didComplete = false
        var didPromote = false
        var didBeginFade = false
        let generation = playerTransitionGeneration
        let cancellation = playerTransitionCancellation
        let finish: () -> Void = { [weak self] in
            guard !didComplete else { return }
            didComplete = true
            cancellation?.discard()
            if self?.playerTransitionCancellation === cancellation {
                self?.playerTransitionCancellation = nil
            }
            completion()
        }

        let promoteIncoming: () -> Bool = { [weak self, weak incoming] in
            guard !didPromote else { return true }
            guard let self, let incoming,
                  self.playerTransitionGeneration == generation,
                  self.transitionPlayerLayer === incoming,
                  incoming.player === newPlayer else {
                return false
            }
            didPromote = true

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let outgoing = self.avPlayerLayer
            self.readyForDisplayObservation?.invalidate()
            incoming.opacity = 1
            self.avPlayerLayer = incoming
            if self.transitionPlayerLayer === incoming {
                self.transitionPlayerLayer = nil
            }
            outgoing.player = nil
            outgoing.removeFromSuperlayer()
            self.startReadyForDisplayObservation()
            self.refreshFreezeFrameVisibility()
            CATransaction.commit()
            CATransaction.flush()
            return true
        }

        let beginFade: () -> Void = { [weak self, weak incoming] in
            guard !didBeginFade, !didComplete, let self, let incoming,
                  self.playerTransitionGeneration == generation,
                  self.transitionPlayerLayer === incoming,
                  incoming.player === newPlayer else { return }
            didBeginFade = true

            let fadeDuration = max(0.12, duration)
            if duration <= 0.01 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                incoming.opacity = 1
                CATransaction.commit()
                if promoteIncoming() { finish() }
                return
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = incoming.presentation()?.opacity ?? incoming.opacity
            fade.toValue = 1
            fade.duration = fadeDuration
            // ease-out：新画面一开始就明显浮现，尾段慢慢收住，比对称 easeInEaseOut 少一段「等它出来」的空档。
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
            incoming.add(fade, forKey: "wallpaperCrossfade")
            incoming.opacity = 1
            CATransaction.commit()
            CATransaction.flush()

            // 显式 CA 动画不依赖 App 是否前台；收尾仍使用固定时序而非 completion。
            // 整个动画期间旧图层仍在下方，所以不会暴露黑底。
            DispatchQueue.main.asyncAfter(deadline: .now() + fadeDuration) {
                guard !didComplete else { return }
                if promoteIncoming() { finish() }
            }
        }

        waitForPreparedPlayerToAdvance(
            player: newPlayer,
            layer: incoming,
            timeout: 1.5,
            completion: beginFade
        )
    }

    /// `AVPlayerItem.readyToPlay` 不代表该 layer 已有可合成帧；仅在预热 layer
    /// 已显示且播放时间推进后才开始淡入，防止把尚未产出的首帧放到最上层。
    private func waitForPreparedPlayerToAdvance(
        player: AVQueuePlayer,
        layer: AVPlayerLayer,
        timeout: TimeInterval,
        completion: @escaping () -> Void
    ) {
        let startedAt = CACurrentMediaTime()
        let initialSeconds = player.currentTime().seconds
        let expectsPlaybackProgress = player.rate > 0 || player.timeControlStatus != .paused
        Task { @MainActor [weak self, weak player, weak layer] in
            guard let self, let player, let layer else { return }
            let deadline = startedAt + timeout
            while CACurrentMediaTime() < deadline {
                guard self.transitionPlayerLayer === layer, layer.player === player else { return }
                let currentSeconds = player.currentTime().seconds
                let advanced = !expectsPlaybackProgress
                    || (initialSeconds.isFinite && currentSeconds.isFinite
                        && abs(currentSeconds - initialSeconds) >= 1.0 / 30.0)
                if CACurrentMediaTime() - startedAt >= 0.05,
                   layer.isReadyForDisplay,
                   advanced {
                    completion()
                    return
                }
                try? await Task.sleep(for: .milliseconds(16))
            }

            guard self.transitionPlayerLayer === layer, layer.player === player else { return }
            AppLogger.warn(
                .wallpaper,
                "Prepared video layer did not advance before crossfade timeout",
                metadata: [
                    "layerReady": layer.isReadyForDisplay,
                    "rate": player.rate,
                    "timeControlStatus": player.timeControlStatus.rawValue,
                    "currentSeconds": player.currentTime().seconds,
                    "initialSeconds": initialSeconds
                ]
            )
            completion()
        }
    }

    /// 若主层或过渡层仍引用指定 player，则断开（旧解码管线释放前必须调用）。
    func detach(player: AVQueuePlayer) {
        if transitionPlayerLayer?.player === player {
            cancelPlayerTransitionIfNeeded()
        }
        if avPlayerLayer.player === player {
            attachPlayer(nil)
        }
    }

    /// 清掉所有不在 keep 集合里的 layer 引用，避免切换壁纸后旧 AVQueuePlayer 被 layer 拖住不释放。
    func purgeDetachedPlayers(keeping livePlayerIDs: Set<ObjectIdentifier>) {
        if let tp = transitionPlayerLayer?.player as? AVQueuePlayer,
           !livePlayerIDs.contains(ObjectIdentifier(tp)) {
            cancelPlayerTransitionIfNeeded()
        }
        if let main = avPlayerLayer.player as? AVQueuePlayer,
           !livePlayerIDs.contains(ObjectIdentifier(main)) {
            attachPlayer(nil)
        }
    }

    /// 双层交叉淡入：旧 AVPlayerLayer 保持可见，新 player 在上层从透明淡入。
    /// 绝不能走纯黑中间帧，否则系统壁纸同步关闭时会露出桌面，副屏表现为“软件壁纸退出”。
    func crossfadeToPlayer(_ newPlayer: AVQueuePlayer, duration: TimeInterval, completion: @escaping () -> Void) {
        cancelPlayerTransitionIfNeeded()
        // 切层前尽量留住旧画面，防止 incoming 未 ready 时露黑。
        captureFreezeFrameIfNeeded(force: true)
        freezeFrameLayer.isHidden = false

        let incoming = AVPlayerLayer(player: newPlayer)
        incoming.videoGravity = avPlayerLayer.videoGravity
        incoming.needsDisplayOnBoundsChange = true
        // 与当前主层同 frame（含 crop/pan/zoom），避免 letterbox 区域闪黑。
        incoming.frame = avPlayerLayer.frame
        // 始终盖在 poster / 旧 player 之上，淡入过程可见；黑场中间帧已去掉。
        presentationTree.contentLayer.addSublayer(incoming)
        transitionPlayerLayer = incoming

        // App 非活跃时 CA 动画 completion 可能永不触发（自动切换常见场景）。
        // 瞬时切换，保证后台 timer 路径也能立刻看到新壁纸。
        let appActive = NSApp.isActive && NSApp.isRunning
        if !appActive || duration <= 0.01 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            incoming.opacity = 1
            avPlayerLayer.videoGravity = incoming.videoGravity
            attachPlayer(newPlayer)
            incoming.player = nil
            incoming.removeFromSuperlayer()
            if transitionPlayerLayer === incoming {
                transitionPlayerLayer = nil
            }
            CATransaction.commit()
            completion()
            return
        }

        incoming.opacity = 0
        let fadeDuration = max(0.12, duration)
        var didComplete = false
        let finish: () -> Void = { [weak self, weak incoming] in
            guard let self, let incoming, self.transitionPlayerLayer === incoming else {
                if !didComplete {
                    didComplete = true
                    completion()
                }
                return
            }
            guard !didComplete else { return }
            didComplete = true

            // 新层已盖住旧层：把主 playerLayer 切到新 player，再卸下过渡层。
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.avPlayerLayer.videoGravity = incoming.videoGravity
            self.attachPlayer(newPlayer)
            incoming.player = nil
            incoming.removeFromSuperlayer()
            if self.transitionPlayerLayer === incoming {
                self.transitionPlayerLayer = nil
            }
            CATransaction.commit()

            completion()
        }

        CATransaction.begin()
        CATransaction.setAnimationDuration(fadeDuration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        CATransaction.setCompletionBlock {
            finish()
        }
        incoming.opacity = 1
        CATransaction.commit()

        // 兜底：若 CA completion 被系统挂起，超时后强制完成，避免永远卡在旧画面。
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeDuration + 0.35) {
            finish()
        }
    }

    /// 显示预览图（锁屏或无权限时使用）
    /// 使用 CALayer（sublayer）而非 NSImageView（subview），确保被容器 layer mask 正确裁剪到 viewport。
    func showPoster(_ image: NSImage) {
        hidePoster()

        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let posterLayer = CALayer()
        posterLayer.contentsGravity = currentCropLayout == nil ? .resizeAspectFill : .resize
        posterLayer.contents = cg
        // poster 必须和 avPlayerLayer 使用完全相同的 frame（含 pan/zoom 偏移），
        // 这样被容器 mask 裁剪后才能显示一致的区域
        posterLayer.frame = currentLayerFrame ?? bounds
        presentationTree.contentLayer.addSublayer(posterLayer)
        storedPosterLayer = posterLayer

        // 同步一份到底层 freeze：hidePoster 后若 AVPlayerLayer 仍空帧，不致露 window 黑底。
        if freezeFrameLayer.contents == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            freezeFrameLayer.contents = cg
            freezeFrameUsesViewportSnapshot = false
            freezeFrameLayer.contentsGravity = currentCropLayout == nil ? .resizeAspectFill : .resize
            presentationTree.mountFreeze(freezeFrameLayer, isViewportSnapshot: false)
            freezeFrameLayer.frame = currentLayerFrame ?? bounds
            CATransaction.commit()
        }
    }

    /// 隐藏预览图
    func hidePoster() {
        storedPosterLayer?.removeFromSuperlayer()
        storedPosterLayer = nil
    }

    /// 显示噪点纹理叠加（Arc 磨砂质感，平铺实现）
    func showGrainOverlay(intensity: Double) {
        hideGrainOverlay()
        guard intensity > 0.01 else { return }

        let targetFrame = currentViewportRect ?? bounds
        let overlayView = GrainPatternOverlayView(frame: targetFrame)
        overlayView.intensity = intensity
        // crop 模式下不能 autoresize（会被拉回 bounds），由 layout() 手动同步到 viewport
        overlayView.autoresizingMask = currentViewportRect != nil ? [] : [.width, .height]
        addSubview(overlayView)
        grainOverlayView = overlayView
    }

    /// 隐藏噪点纹理
    func hideGrainOverlay() {
        grainOverlayView?.removeFromSuperview()
        grainOverlayView = nil
    }

    override func layout() {
        super.layout()
        // Recompute point geometry from the saved normalized layout after resize/backing changes.
        applyCropLayout(currentCropLayout)
    }

}

/// 视频壁纸颗粒蒙层视图
///
/// NSWindow overlay：半透明黑色噪点 + 普通 alpha 混合。
private final class GrainPatternOverlayView: NSView {
    var intensity: Double = 0.5 {
        didSet { updateOpacity() }
    }

    private var grainImage: CGImage?
    private let tileSize = CGSize(width: 2048, height: 2048)

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        if window != nil { setupGrain() }
    }

    private func setupGrain() {
        guard let layer = self.layer else { return }

        if grainImage == nil {
            grainImage = generateFilmGrainTexture(size: tileSize)
        }
        layer.contents = grainImage
        layer.contentsGravity = .resizeAspectFill
        updateOpacity()
    }

    private func updateOpacity() {
        layer?.opacity = Float(intensity * 0.10)
    }

    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        layer?.frame = bounds
    }

    /// 生成暗色噪点纹理（黑色为主，用于 alpha 混合压暗）
    private func generateFilmGrainTexture(size: CGSize) -> CGImage? {
        guard size.width > 0, size.height > 0 else { return nil }

        let context = CIContext(options: [.workingColorSpace: NSNull()])

        // 1. 基础白噪声
        guard let noiseFilter = CIFilter(name: "CIRandomGenerator") else { return nil }
        let margin: CGFloat = 4
        let noiseSize = CGSize(width: size.width + margin * 2, height: size.height + margin * 2)
        let baseNoise = noiseFilter.outputImage?.cropped(to: CGRect(origin: .zero, size: noiseSize))
            ?? CIImage(color: CIColor(red: 0.0, green: 0.0, blue: 0.0))

        // 2. 柔化：0.6px 让单像素噪点变成有机颗粒簇
        guard let blurFilter = CIFilter(name: "CIGaussianBlur") else { return nil }
        blurFilter.setValue(baseNoise, forKey: kCIInputImageKey)
        blurFilter.setValue(0.6, forKey: kCIInputRadiusKey)
        let blurred = blurFilter.outputImage ?? baseNoise

        // 3. 颜色矩阵：映射到 0.0~0.15 暗色范围
        guard let matrixFilter = CIFilter(name: "CIColorMatrix") else { return nil }
        matrixFilter.setValue(blurred, forKey: kCIInputImageKey)
        matrixFilter.setValue(CIVector(x: 0.10, y: 0, z: 0, w: 0), forKey: "inputRVector")
        matrixFilter.setValue(CIVector(x: 0, y: 0.10, z: 0, w: 0), forKey: "inputGVector")
        matrixFilter.setValue(CIVector(x: 0, y: 0, z: 0.10, w: 0), forKey: "inputBVector")
        matrixFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
        matrixFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")
        let grain = matrixFilter.outputImage ?? blurred

        let final = grain.cropped(to: CGRect(origin: CGPoint(x: margin, y: margin), size: size))
        return context.createCGImage(final, from: final.extent)
    }
}



// MARK: - NSWorkspace 扩展：设置壁纸到所有 Spaces

extension NSWorkspace {
    /// AppKit 实际识别的全空间写入键（`-[NSWorkspace setDesktopImageURL:forScreen:options:error:]`
    /// 读取 `NSWorkspaceDesktopImageAllSpacesKey`，遍历 `NSCGSSpace.allManagedSpaces`
    /// 逐 Space 调用 `DesktopPictureSetDisplayForSpace`）。
    static let desktopImageAllSpacesOptionKey = DesktopImageOptionKey(
        rawValue: "NSWorkspaceDesktopImageAllSpacesKey"
    )

    /// 设置桌面壁纸到指定屏幕的**用户桌面 Spaces**（禁止向全屏/分屏/系统 Space 写入）。
    /// 仅当所有托管显示器上全部 Space 均为普通用户桌面且目标屏存在多个桌面 Space 时，
    /// 才附带 `NSWorkspaceDesktopImageAllSpacesKey` 批量写入；其余情况降级为当前单 Space 写入，
    /// 目标屏处于非用户 Space 时延迟写入，待切回普通桌面 Space 后由 `DesktopWallpaperSyncManager` 补同步。
    @MainActor
    func setDesktopImageURLForAllSpaces(_ url: URL, for screen: NSScreen,
                                        options: [DesktopImageOptionKey: Any] = [:],
                                        restoringOriginal: Bool = false,
                                        preferAllSpaces: Bool = true,
                                        isCurrent: @escaping @MainActor () -> Bool = { true }) throws {
        // Rendering opt-in for an isolated test never authorizes changing the
        // user's persisted system wallpaper or broadcasting production events.
        guard !BackgroundRuntimeRole.isIsolatedTest else { throw CocoaError(.featureUnsupported) }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileReadNoSuchFile) }
        guard restoringOriginal || (isCurrent() && DesktopWallpaperSyncManager.permitsWrite(to: screen)) else {
            throw CancellationError()
        }
        let writeDecision = DesktopWallpaperSyncManager.spaceWriteDecision(
            for: screen,
            preferAllSpaces: preferAllSpaces
        )
        if writeDecision == .deferOffDesktop {
            // 全屏 / 分屏 / 系统 Space 不写系统壁纸，避免把一次性 Space UUID 永久刻进 Index.plist。
            // 保持正常返回，让调用方继续登记目标壁纸；切回普通桌面 Space 时由 DesktopWallpaperSyncManager 补同步。
            if BackgroundRuntimeRole.isHelper {
                DesktopWallpaperSyncManager.shared.cancelWriteCheck(for: screen)
            }
            return
        }
        let before = desktopImageURL(for: screen)
        var retried = false
        if writeDecision == .allSpaces {
            var merged = options
            merged[Self.desktopImageAllSpacesOptionKey] = NSNumber(value: true)
            do {
                try setDesktopImageURL(url, for: screen, options: merged)
            } catch {
                // 非公开选项不受支持时仍可走公开的当前桌面接口。
                guard !restoringOriginal, isCurrent(),
                      DesktopWallpaperSyncManager.permitsWrite(to: screen),
                      DesktopWallpaperSyncManager.allowsCurrentSpaceWrite(for: screen) else { throw error }
                try setDesktopImageURL(url, for: screen, options: options)
                retried = true
            }
        } else {
            try setDesktopImageURL(url, for: screen, options: options)
        }
        if BackgroundRuntimeRole.isHelper, !restoringOriginal {
            DesktopWallpaperSyncManager.shared.monitorWrite(url, on: screen, options: options,
                before: before, alreadyRetried: retried, isCurrent: isCurrent)
        }

        // 触发系统桌面壁纸刷新通知，促使所有已有 Spaces 同步新壁纸
        // 同时帮助状态栏根据新壁纸重新计算深色/浅色外观
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.apple.desktop"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
