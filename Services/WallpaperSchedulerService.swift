import Foundation
import Combine
import AppKit
import IOKit.ps

@MainActor
class WallpaperSchedulerService: ObservableObject {
    static let shared = WallpaperSchedulerService()

    @Published var config: SchedulerConfig = .default
    @Published var isRunning: Bool = false
    private var isPreparingForProcessTermination = false

    /// Tracks last-applied item ID per screen to avoid immediate repeats.
    private var lastChangedItemIDs: [String: String] = [:]
    /// 每个调度状态键的轮换历史（itemID，按应用顺序追加，末尾最新）。
    /// 仅存活于本次运行，用于「上一张」手动回退；重启后历史为空即禁用。
    private var rotationHistoryByStateKey: [String: [String]] = [:]
    private var lastSelectedSwitchTitle: String?
    private var lastSwitchDispatched: Bool = false
    /// Tracks last change time per screen to honor per-display intervals.
    private var lastChangeTimes: [String: Date] = [:]
    /// Tracks already-used item IDs per screen in the current random round to avoid duplicates within a full cycle.
    private var usedItemIDs: [String: Set<String>] = [:]
    /// Per-screen in-flight set for "播完即换" — blocks concurrent applies.
    private var onEndSwitchInFlightScreens = Set<String>()
    /// 「播完即换但没有秒级兜底」这一状态的**签名去重**记录（key = screenID）。
    /// 该状态本身是刻意语义（`webSceneSwitchSeconds == nil` = 只等播完通知），
    /// 但一旦播完事件链断掉，该屏就永久静止且日志里零痕迹。这里在**签名变化时**
    /// 打一条 notice，既能定位又不刷屏（不按时间限流：状态切换的那一刻不能被吞）。
    private var onEndIdleLogSignatures: [String: String] = [:]
    /// Cancellable tasks for independent-screen on-end applies. The task must
    /// be drained before a manual apply starts, otherwise its awaited renderer
    /// work can finish later and overwrite the user's selection.
    private var onEndSwitchTasks: [String: Task<Void, Never>] = [:]
    private var onEndSwitchGeneration: UInt64 = 0
    /// Earliest time another on-end apply is allowed for a screen (post-apply cooldown).
    private var onEndSwitchCooldownUntilByScreen: [String: Date] = [:]
    /// Ignore another on-end trigger for the same screen within this window after apply returns.
    private let onEndSwitchCooldown: TimeInterval = 1.5
    /// A timed multi-screen batch is one transaction. Later timer ticks must
    /// not race it while renderer/player setup is still awaiting.
    private var timedRotationTask: Task<Void, Never>?
    private var timedRotationGeneration: UInt64 = 0
    /// Shared-decoder playback has one logical end event even though every
    /// attached display may observe the underlying AVPlayerItem.
    private var globalOnEndSwitchCooldownUntil: Date?
    /// 使关闭全局同步之前启动的全局任务失效，禁止其晚到结果覆盖各屏状态。
    private var globalRotationGeneration: UInt64 = 0
    private var displayModeTransitionGeneration: UInt64 = 0
    private var displayModeTransitionTask: Task<Void, Never>?

    /// One-shot deadline timer: fire at the earliest due switch, then recompute.
    private var dispatchTimer: DispatchSourceTimer?
    /// After a failed timed apply, retry this screen no earlier than this date
    /// (avoids waiting a full user interval on transient failures).
    private var failedApplyRetryAfter: [String: Date] = [:]
    private var pendingCleanupWorkItem: DispatchWorkItem?
    private let userDefaultsKey = "wallpaper_scheduler_config"
    private let usedItemIDsKey = "wallpaper_scheduler_used_item_ids_v1"
    private let lastChangeTimesKey = "wallpaper_scheduler_last_change_times_v1"
    private let lastChangedItemIDsKey = "wallpaper_scheduler_last_changed_item_ids_v1"
    private let displayFingerprintsKey = "wallpaper_scheduler_display_fingerprints_v1"
    private let logTag = "[WallpaperScheduler]"
    private let globalSchedulerStateKey = "__global_display_sync__"
    /// 用户从状态栏手动关闭壁纸后抑制定时轮换的屏幕（含全局键）。
    /// 该屏重新出现活跃动态壁纸（用户手动开启/设置）时由 tick 自然解除。
    private let userSuppressedScreensKey = "wallpaper_scheduler_user_suppressed_v1"
    private var userSuppressedScreenIDs: Set<String> = []
    /// Match existing "interval - 0.5" eligibility slack.
    private let intervalEligibilitySlack: TimeInterval = 0.5
    /// Short poll when apply is blocked (manual set in flight, batch running).
    private let deferredRetryDelay: TimeInterval = 5
    /// Retry soon after a failed timed apply instead of waiting a full interval.
    private let failedApplyRetryDelay: TimeInterval = 15
    /// When a managed library root is unavailable (for example, its external
    /// volume is disconnected), avoid probing every registered item path.
    private let unavailableLibraryRetryDelay: TimeInterval = 60
    private let minimumTimerDelay: TimeInterval = 0.25
    private let scheduleLeeway: DispatchTimeInterval = .milliseconds(200)
    private var isScreenLocked = false
    /// 锁屏期间到达的「播完即换」事件（观察者已把旧视频 pause+seek(0)）。
    /// screenIsUnlocked 分布式通知偶发丢失时 isScreenLocked 会卡死，
    /// 这些事件解锁后由 drainPendingOnEndSwitches 重放，避免该屏永远停在封面帧。
    private var pendingOnEndSwitchScreenIDs: Set<String> = []
    private var lastUnlockSwitchTime: Date?
    private var globalRotationTask: Task<Void, Never>?
    /// A manual next request must not be lost when a timed/on-end global
    /// rotation is still committing its renderer transaction.
    private struct PendingManualGlobalRotation {
        let overrideOrder: ScheduleOrder?
        let preferImmediatePresentation: Bool
    }
    private var activeGlobalRotationIsManual = false
    private var pendingManualGlobalRotation: PendingManualGlobalRotation?
    /// Blocks a timer callback while a user-initiated apply is committing.
    private var manualWallpaperApplyInFlight = false
    /// Non-nil when a manual apply is scoped to specific screens (global sync off).
    private var manualWallpaperApplyScreenIDs: Set<String>?

    private func isManualWallpaperApplyInFlight(for screenID: String) -> Bool {
        guard manualWallpaperApplyInFlight else { return false }
        guard let scoped = manualWallpaperApplyScreenIDs else { return true }
        return scoped.contains(screenID)
    }
    /// Cached per-root health result; UI reads only this cache.
    /// Actual switches retain root and candidate/resource preflight checks.
    private var managedLibraryRootAvailability: (path: String, isAvailable: Bool)?
    private var unavailableLibraryRetryUntil: Date?
    /// 后台 stat 节流时间戳（防止休眠卷被高频轮询反复唤醒）。
    private var lastRootAvailabilityRefreshAt: Date?
    /// Real applies quarantine missing sources briefly, not for the entire process:
    /// an external volume/file can recover without a library notification.
    private var unavailableSchedulableItemRetryAfter: [String: Date] = [:]
    private var schedulableLibrarySubscriptions = Set<AnyCancellable>()
    /// Only pure on-end Workshop entries need bake health to answer a UI query.
    /// Key by record ID + the complete artifact identity, never a hash of the library.
    private struct CachedBakedAvailability: Sendable {
        let artifact: SceneBakeArtifact
        let isUsable: Bool
        let expiresAt: Date
    }
    private var bakedAvailabilityByRecordID: [String: CachedBakedAvailability] = [:]
    private var pendingBakedAvailability: [String: SceneBakeArtifact] = [:]
    private var bakedAvailabilityGeneration: UInt64 = 0
    private var isBakedAvailabilityRefreshScheduled = false
    private static let bakedAvailabilityQueue = DispatchQueue(label: "com.waifux.scheduler.bake-availability", qos: .utility)
    private let bakedAvailabilityLifetime: TimeInterval = 60

    /// Persists screenID → fingerprint mapping so that display configs can be
    /// relinked after sleep/wake when CGDirectDisplayID may change on external monitors.
    private var displayFingerprints: [String: String] = [:]

    /// didChangeScreenParameters 到达后的收敛窗口标志。唤醒/重启期间系统会连发
    /// 多次排布未稳的通知（主屏锚点平移、分辨率协商、晚到的显示器枚举），
    /// 期间禁止按绝对 position 指纹迁移配置，否则会把两块同型号屏的配置互换。
    private var isScreenArrangementSettling = false
    private var screenChangeGeneration: UInt64 = 0
    private var isSystemSleeping = false
    private var pendingUnlockSwitch = false
    private var shouldStartAfterDisplayRestore = false
    private var unlockRotationTask: Task<Void, Never>?
    /// 观测到的「任一屏被自动暂停记账压住」状态，用于 tick 跳过与日志去重。
    private var rotationSuppressedByAutoPause = false
    /// 轮换跟随自动暂停：前台 / 非活动屏 / 全屏覆盖 / 窗口覆盖比例任一原因
    /// 压住的按屏集合。电池全局暂停走 `isBatteryRotationSuspended` 单独通道。
    private var autoPausedScreenIDsForRotation: Set<String> {
        DynamicWallpaperAutoPauseManager.shared.autoPausedScreenIDsForRotation
    }
    /// 自动暂停挂起期间的轻轮询间隔：定时器以此节奏空转检查暂停是否解除，
    /// 解除后立即恢复正常轮换节奏。
    private let autoPausePollDelay: TimeInterval = 5
    /// 每个进程只记录一次「按精确指纹认领归属」的日志，避免设置页读路径刷屏。
    private var loggedExactFingerprintOwners: Set<String> = []
    /// 排布超过采样上限后先放行调度，把配置迁移延后到一次稳定复核。
    private var pendingSettledScreenReconcile = false
    private var pendingSettledScreenReconcileAttempts = 0
    /// 0.9s 一次采样；外接屏协商 / 唤醒风暴实测 8~12 次，取 12 覆盖单轮风暴。
    private static let maxScreenArrangementSamples = 12
    private var canScheduleForCurrentScreens: Bool {
        !isSystemSleeping && !isScreenArrangementSettling
    }

    /// 视频播放完成通知（用于"播完即换"模式）
    static let videoPlaybackEndedNotification = Notification.Name("com.waifux.scheduler.videoPlaybackEnded")

    var isGlobalDisplaySyncEnabled: Bool {
        config.isGlobalDisplaySyncEnabled
    }

    var globalDisplayConfig: DisplaySchedulerConfig {
        config.globalDisplayConfig
    }

    private init() {
        // Remote UI queries also own a transient availability cache. Invalidate it
        // on root/content changes even though this process never runs the timer.
        for name in [Notification.Name.managedLibraryContentsChanged, .downloadPathChanged] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleManagedLibraryChanged), name: name, object: nil
            )
        }
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.observe { [weak self] snapshot in
                guard let self, let values = snapshot["scheduler"] as? [String: Any] else { return }
                if let data = values["config"] as? Data, let config = try? JSONDecoder().decode(SchedulerConfig.self, from: data) { self.config = config }
                self.isRunning = values["running"] as? Bool ?? false
            }
            return
        }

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
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleSystemWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil
        )
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(handleSystemDidWake), name: name, object: nil
            )
        }
        // 监听视频播放完成通知（用于"播完即换"模式）
        DistributedNotificationCenter.default.addObserver(
            self,
            selector: #selector(handleVideoPlaybackEnded(_:)),
            name: Self.videoPlaybackEndedNotification,
            object: nil
        )
        // LockScreenWallpaperService 的播放状态（进程内通知，带唤醒/解锁后的
        // session 校正）。com.apple.screenIsUnlocked 分布式通知偶发丢失会让
        // 本地 isScreenLocked 永久卡死（定时器被取消、on-end 事件全被丢弃），
        // 这里订阅校正后的状态作为自愈来源。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLockScreenPlaybackStateDidChange(_:)),
            name: LockScreenWallpaperService.playbackStateNotification,
            object: nil
        )
        // issue #119：电池供电 + 用户开启「电池时暂停自动轮换」时，轮换必须停，
        // 否则到点重新加载视频壁纸会把刚暂停的渲染重新激活。
        setupBatteryMonitoring()

        // 轮换跟随自动暂停：任一屏的自动暂停记账翻转时取消/重排下一次定时轮换，
        // 与电池挂起（`isBatteryRotationSuspended`）同一条「暂停即停表」语义。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAutoPauseTrackingDidChange),
            name: DynamicWallpaperAutoPauseManager.autoPauseTrackingDidChangeNotification,
            object: nil
        )
    }

    // MARK: - 电池轮换暂停

    private var powerRunLoopSource: CFRunLoopSource?
    private var isOnBatteryPower = false

    /// 电池供电 + 用户开启「电池时暂停自动轮换」时挂起定时轮换。
    ///
    /// 与 `pause_on_battery_power`（暂停播放）分开：用户可能希望电池下继续换
    /// 静态壁纸，只是不重新播放动态壁纸。默认开启（与 issue 期望一致）。
    private var isBatteryRotationSuspended: Bool {
        guard BackgroundRuntimeRole.isHelper else { return false }
        let pauseRotation = WaifuXPreferences.shared
            .object(forKey: "pause_rotation_on_battery") as? Bool ?? true
        // 只在用户本来就想在电池下暂停动态壁纸时才接管轮换；没开电池暂停的人
        // 不应因为升级而被静默停掉轮换。
        let pausePlayback = DynamicWallpaperAutoPauseManager.shared.pauseOnBatteryPower
        return pauseRotation && pausePlayback && isOnBatteryPower
    }

    /// 设置变更或电源切换后调用（由 Helper 命令路由 / IOKit 通知驱动）。
    func reevaluateBatterySuspension() {
        guard BackgroundRuntimeRole.isHelper else { return }
        updateBatteryState()
        if isBatteryRotationSuspended {
            cancelDispatchTimer()
            cancelTimedRotation()
            print("\(logTag) Battery rotation pause active, suspending rotation")
        } else if isRunning {
            scheduleNextChange()
            print("\(logTag) Battery rotation pause released, resuming rotation")
        }
    }

    private func setupBatteryMonitoring() {
        updateBatteryState()
        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let callback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { ctx in
            guard let ctx else { return }
            // IOKit 回调在主 runloop；同步断言主 actor 后直接驱动轮换挂起/恢复。
            MainActor.assumeIsolated {
                Unmanaged<WallpaperSchedulerService>.fromOpaque(ctx)
                    .takeUnretainedValue()
                    .handlePowerSourceChanged()
            }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerRunLoopSource = source
        }
        // 冷启动时若已经在电池上，先按当前状态挂起。
        reevaluateBatterySuspension()
    }

    private func updateBatteryState() {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return
        }
        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?
                    .takeUnretainedValue() as? [String: Any],
                  let state = info[kIOPSPowerSourceStateKey] as? String else { continue }
            isOnBatteryPower = (state == kIOPSBatteryPowerValue)
            return
        }
    }

    private func handlePowerSourceChanged() {
        reevaluateBatterySuspension()
    }

    // MARK: - 轮换跟随自动暂停

    /// 指定屏当前是否被自动暂停原因（前台 / 非活动屏 / 全屏覆盖 / 窗口覆盖）压住。
    /// 全局同步模式只有一个逻辑 state key，任一屏被压住都视为整组被压住。
    private func isRotationSuspendedByAutoPause() -> Bool {
        guard BackgroundRuntimeRole.isHelper else { return false }
        return !autoPausedScreenIDsForRotation.isEmpty
    }

    /// 自动暂停记账翻转回调：暂停出现 → 轻轮询尽快感知解除时机；原因全部
    /// 解除 → 立即重排定时器，让因暂停跳过的轮换尽快补上
    /// （lastChangeTimes 未动，仍是原定时刻）。
    @objc private func handleAutoPauseTrackingDidChange() {
        guard isRunning, !isScreenLocked, canScheduleForCurrentScreens,
              !isBatteryRotationSuspended else { return }
        let suppressed = isRotationSuspendedByAutoPause()
        if suppressed != rotationSuppressedByAutoPause {
            print("\(logTag) Auto-pause tracking flipped (\(rotationSuppressedByAutoPause)→\(suppressed)); \(suppressed ? "deferring" : "rescheduling") rotation")
        }
        rotationSuppressedByAutoPause = suppressed
        if suppressed {
            // 挂起期间低频轮询，兼顾「解除后尽快恢复轮换」与省电。
            scheduleNextChange(earliestDelay: autoPausePollDelay)
        } else {
            scheduleNextChange()
        }
    }

    @objc private func handleVideoPlaybackEnded(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let screenID = userInfo["screenID"] as? String else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 轮换跟随自动暂停：壁纸被自动暂停期间到达的播完事件不切换
            // （换片会重新激活渲染）。恢复播放后视频从头再走一遍片尾，
            // 会再次触发播完事件，轮换不丢。
            if self.autoPausedScreenIDsForRotation.contains(screenID) {
                print("\(self.logTag) Skipping on-end switch for screen \(screenID): wallpaper auto-paused")
                return
            }
            if self.displayModeTransitionTask != nil,
               !self.config.isGlobalDisplaySyncEnabled {
                print("\(self.logTag) Ignoring playback-end event during global-to-independent transition")
                return
            }
            if self.config.isGlobalDisplaySyncEnabled {
                // 全局同步：任一屏被自动暂停压住时整组不换（与定时路径同口径）。
                if !self.autoPausedScreenIDsForRotation.isEmpty {
                    print("\(self.logTag) Skipping global on-end switch: some screens auto-paused")
                    return
                }
                self.applyNextGlobalWallpaper(requiredMode: .onEnd)
            } else {
                self.triggerNextWallpaper(for: screenID)
            }
        }
    }

    /// 为指定屏幕触发下一次壁纸更换（用于"播完即换"模式）
    private func triggerNextWallpaper(for screenID: String) {
        applyNextWallpaper(for: screenID, requiredMode: .onEnd)
    }

    /// 手动为指定屏幕切换下一张壁纸。即使该屏幕暂时关闭自动切换，也允许使用
    /// 已保存的轮换范围、顺序和文件夹过滤来选取下一张。
    func triggerNextWallpaperNow(for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.triggerNextWallpaperNow", ["screenID": screenID]); return }

        print("\(logTag) Manual next wallpaper requested for screen \(screenID)")
        if config.isGlobalDisplaySyncEnabled {
            applyNextGlobalWallpaper(requiredMode: nil, preferImmediatePresentation: true)
            return
        }
        applyNextWallpaper(for: screenID, requiredMode: nil, preferImmediatePresentation: true)
    }

    /// 手动回到上一张：从该状态键的轮换历史里取「当前的上一个」直接应用。
    /// 全局同步走全局历史；单屏走该屏历史。历史为空（App 刚启动）时 no-op 并返回 false。
    @discardableResult
    func triggerPreviousWallpaperNow(for screenID: String) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.triggerPreviousWallpaperNow", ["screenID": screenID]); return false }

        let stateKey = config.isGlobalDisplaySyncEnabled
            ? globalSchedulerStateKey
            : screenID
        guard let previousID = previousItemID(forStateKey: stateKey) else {
            print("\(logTag) Previous wallpaper unavailable for \(stateKey): no history")
            return false
        }
        print("\(logTag) Manual previous wallpaper requested for \(stateKey) -> \(previousID)")
        if config.isGlobalDisplaySyncEnabled {
            applyHistoryItemGlobally(itemID: previousID)
            return true
        }
        applyHistoryItem(itemID: previousID, toScreenID: screenID)
        return true
    }

    /// 历史里是否有可回退的上一张（当前项之前至少还有一个有效条目）。
    func hasWallpaperHistory(for screenID: String) -> Bool {
        let stateKey = config.isGlobalDisplaySyncEnabled
            ? globalSchedulerStateKey
            : screenID
        return previousItemID(forStateKey: stateKey) != nil
    }

    /// 取状态键的「上一个」itemID：历史末尾是当前项（由应用成功后记录），
    /// 弹出末尾后的新末尾即上一张。历史不足两条时视为无历史。
    private func previousItemID(forStateKey stateKey: String) -> String? {
        guard var history = rotationHistoryByStateKey[stateKey], history.count >= 2 else { return nil }
        let currentID = lastChangedItemIDs[stateKey]
        if let tail = history.last, tail == currentID {
            history.removeLast()
        }
        return history.last
    }

    /// 应用成功后把 itemID 记入该状态键的历史（相邻重复折叠，封顶 32 条）。
    private func recordRotationHistory(itemID: String, stateKey: String) {
        var history = rotationHistoryByStateKey[stateKey] ?? []
        if history.last == itemID { return }
        history.append(itemID)
        if history.count > 32 {
            history.removeFirst(history.count - 32)
        }
        rotationHistoryByStateKey[stateKey] = history
    }

    /// 「上一张」的物化应用（单屏）：与手动下一张同链路（applyItem + 强制合帧）。
    /// 任务句柄复用 onEndSwitchTasks，先取消同屏在途任务，避免互相覆盖。
    private func applyHistoryItem(itemID: String, toScreenID screenID: String) {
        guard let liveScreen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
            print("\(logTag) Previous wallpaper: screen \(screenID) not found")
            return
        }
        onEndSwitchTasks[screenID]?.cancel()
        let displayConfig = resolvedDisplayConfig(for: liveScreen)
        let items = getSchedulableItems(for: displayConfig)
        guard let item = items.first(where: { $0.id == itemID }) else {
            print("\(logTag) Previous wallpaper item \(itemID) no longer schedulable for \(screenID)")
            return
        }
        let generation = onEndSwitchGeneration
        let task = Task { @MainActor in
            defer {
                if self.onEndSwitchGeneration == generation {
                    self.onEndSwitchTasks.removeValue(forKey: screenID)
                }
            }
            print("\(logTag) Applying previous wallpaper '\(item.title)' to screen \(screenID)")
            let success = await self.applyItem(item, toScreenID: screenID, preferImmediatePresentation: true)
            guard !Task.isCancelled,
                  self.onEndSwitchGeneration == generation else { return }
            if success {
                self.lastChangeTimes[screenID] = Date()
                self.lastChangedItemIDs[screenID] = item.id
                self.popRotationHistoryTail(to: item.id, stateKey: screenID)
                self.persistSchedulerState()
                VideoWallpaperManager.shared.forceCommitDesktopPresentation(on: [liveScreen])
            } else {
                print("\(logTag) Failed to apply previous wallpaper '\(item.title)' to screen \(screenID)")
            }
        }
        onEndSwitchTasks[screenID] = task
    }

    /// 「上一张」的物化应用（全局同步）：复用 globalRotationTask 门，
    /// in-flight 时直接拒绝（与 changeGlobalWallpaperIfNeeded 的 coalescing 同语义）。
    private func applyHistoryItemGlobally(itemID: String) {
        guard globalRotationTask == nil else {
            print("\(logTag) Global rotation already in flight; previous skipped")
            return
        }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let items = getSchedulableItems(for: config.globalDisplayConfig)
        guard let item = items.first(where: { $0.id == itemID }) else {
            print("\(logTag) Previous wallpaper item \(itemID) no longer schedulable globally")
            return
        }
        let generation = globalRotationGeneration
        activeGlobalRotationIsManual = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.globalRotationGeneration == generation {
                    self.globalRotationTask = nil
                    self.activeGlobalRotationIsManual = false
                    if self.isRunning { self.scheduleNextChange() }
                }
            }
            let success = await self.applyItemGlobally(item, to: screens, preferImmediatePresentation: true)
            guard !Task.isCancelled,
                  self.globalRotationGeneration == generation,
                  self.config.isGlobalDisplaySyncEnabled else {
                return
            }
            if success {
                self.failedApplyRetryAfter.removeValue(forKey: self.globalSchedulerStateKey)
                self.lastChangeTimes[self.globalSchedulerStateKey] = Date()
                self.lastChangedItemIDs[self.globalSchedulerStateKey] = item.id
                self.popRotationHistoryTail(to: item.id, stateKey: self.globalSchedulerStateKey)
                self.persistSchedulerState()
                VideoWallpaperManager.shared.forceCommitDesktopPresentation(on: screens)
            } else {
                print("\(self.logTag) Failed to apply previous wallpaper '\(item.title)' globally")
            }
        }
        globalRotationTask = task
    }

    /// 「上一张」成功后收拢历史尾部，避免连续回退时在两张之间来回弹跳。
    private func popRotationHistoryTail(to itemID: String, stateKey: String) {
        var history = rotationHistoryByStateKey[stateKey] ?? []
        if let index = history.lastIndex(of: itemID) {
            history.removeSubrange((index + 1)..<history.endIndex)
        } else {
            history = [itemID]
        }
        rotationHistoryByStateKey[stateKey] = history
    }

    /// 调度器应用成功后的统一落账：更新当前项 + 追加轮换历史。
    /// 各调度路径在原来写 `lastChangedItemIDs[key] = item.id` 的地方改调这个。
    private func noteApplied(itemID: String, stateKey: String) {
        lastChangedItemIDs[stateKey] = itemID
        recordRotationHistory(itemID: itemID, stateKey: stateKey)
    }

    struct ShortcutSwitchResult: Sendable {
        let triggered: Bool
        let title: String?
        let noItems: Bool
        let noHistory: Bool
    }

    func triggerNextWallpaperForShortcut(for screenID: String) -> ShortcutSwitchResult {
        guard hasSchedulableItems(for: screenID) else {
            return ShortcutSwitchResult(triggered: false, title: nil, noItems: true, noHistory: false)
        }
        lastSelectedSwitchTitle = nil
        lastSwitchDispatched = false
        if config.isGlobalDisplaySyncEnabled {
            applyNextGlobalWallpaper(requiredMode: nil, preferImmediatePresentation: true)
            if lastSwitchDispatched {
                VideoWallpaperManager.shared.forceCommitDesktopPresentation()
            }
        } else {
            applyNextWallpaper(for: screenID, requiredMode: nil, preferImmediatePresentation: true)
            if lastSwitchDispatched,
               let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                VideoWallpaperManager.shared.forceCommitDesktopPresentation(on: [screen])
            }
        }
        let dispatched = lastSwitchDispatched
        let title = lastSelectedSwitchTitle
        lastSwitchDispatched = false
        lastSelectedSwitchTitle = nil
        guard dispatched else {
            return ShortcutSwitchResult(triggered: false, title: nil, noItems: true, noHistory: false)
        }
        return ShortcutSwitchResult(triggered: true, title: title, noItems: false, noHistory: false)
    }

    func triggerPreviousWallpaperForShortcut(for screenID: String) -> ShortcutSwitchResult {
        guard hasSchedulableItems(for: screenID) else {
            return ShortcutSwitchResult(triggered: false, title: nil, noItems: true, noHistory: false)
        }

        let isGlobal = config.isGlobalDisplaySyncEnabled
        let stateKey = isGlobal ? globalSchedulerStateKey : screenID
        let displayConfig: DisplaySchedulerConfig
        if isGlobal {
            displayConfig = config.globalDisplayConfig
        } else if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
            displayConfig = resolvedDisplayConfig(for: screen)
        } else {
            displayConfig = unresolvedDisplayConfig
        }

        let items = getSchedulableItems(for: displayConfig)
        guard !items.isEmpty else {
            return ShortcutSwitchResult(triggered: false, title: nil, noItems: true, noHistory: false)
        }

        let targetItem: SchedulableItem?
        if let previousID = previousItemID(forStateKey: stateKey),
           let historyItem = items.first(where: { $0.id == previousID }) {
            targetItem = historyItem
        } else if displayConfig.order == .sequential, items.count >= 2 {
            let currentID = lastChangedItemIDs[stateKey]
            let currentIndex = currentID.flatMap { id in items.firstIndex(where: { $0.id == id }) } ?? 0
            let previousIndex = (currentIndex - 1 + items.count) % items.count
            targetItem = items[previousIndex]
        } else {
            targetItem = nil
        }

        guard let target = targetItem else {
            print("\(logTag) Previous wallpaper unavailable for \(stateKey): no history")
            return ShortcutSwitchResult(triggered: false, title: nil, noItems: false, noHistory: true)
        }

        print("\(logTag) Shortcut previous wallpaper requested for \(stateKey) -> \(target.id)")
        if isGlobal {
            applyHistoryItemGlobally(itemID: target.id)
            VideoWallpaperManager.shared.forceCommitDesktopPresentation()
        } else {
            applyHistoryItem(itemID: target.id, toScreenID: screenID)
            if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                VideoWallpaperManager.shared.forceCommitDesktopPresentation(on: [screen])
            }
        }
        return ShortcutSwitchResult(triggered: true, title: target.title, noItems: false, noHistory: false)
    }

    func triggerNextGlobalWallpaperNow() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.triggerNextGlobalWallpaperNow", [:]); return }

        applyNextGlobalWallpaper(requiredMode: nil, preferImmediatePresentation: true)
    }

    func triggerRandomWallpaperNow(for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.triggerRandomWallpaperNow", ["screenID": screenID]); return }

        if config.isGlobalDisplaySyncEnabled {
            applyNextGlobalWallpaper(requiredMode: nil, overrideOrder: .random, preferImmediatePresentation: true)
            return
        }
        applyNextWallpaper(for: screenID, requiredMode: nil, overrideOrder: .random, preferImmediatePresentation: true)
    }

    /// Menu/button availability is a metadata query, not a playback preflight.
    /// Actual next/previous/apply paths still build and validate real candidates.
    func hasSchedulableItems(for screenID: String) -> Bool {
        observeSchedulableLibraryChangesIfNeeded()
        guard isCachedManagedLibraryAvailableForUI() else { return false }
        let screen = NSScreen.screens.first { $0.wallpaperScreenIdentifier == screenID }
        if let screen, hasUnresolvedSavedOwner(for: screen) { return false }
        let displayConfig = config.isGlobalDisplaySyncEnabled
            ? config.globalDisplayConfig
            : screen.map { resolvedDisplayConfig(for: $0) } ?? unresolvedDisplayConfig
        return hasMetadataSchedulableItems(for: displayConfig)
    }

    private func hasMetadataSchedulableItems(for displayConfig: DisplaySchedulerConfig) -> Bool {
        let requiresPlaybackEnd = displayConfig.isOnEndMode && displayConfig.webSceneSwitchSeconds == nil
        let now = Date()
        if displayConfig.includeWallpapers && !requiresPlaybackEnd,
           WallpaperLibraryService.shared.downloadRecords.contains(where: { record in
               record.isActive && matchesSchedulableFolder(record.folderID, for: displayConfig)
                   && !isUnavailableSchedulableItem("wp_dl_\(record.id)", now: now)
           }) { return true }

        guard displayConfig.includeMedia else { return false }
        return MediaLibraryService.shared.downloadRecords.contains { record in
            guard record.isActive, matchesSchedulableFolder(record.folderID, for: displayConfig),
                  !isUnavailableSchedulableItem("media_dl_\(record.id)", now: now) else { return false }
            let ext = (record.localFilePath as NSString).pathExtension.lowercased()
            let isDirectVideo = schedulableMediaExtensions.contains(ext)
            let isWorkshop = record.item.id.hasPrefix("workshop_")
            guard isDirectVideo || isWorkshop else { return false }
            guard requiresPlaybackEnd else { return true }
            // Match the real candidate path: an explicit .web entry is excluded
            // even when it has a bake, while video-declared Workshop stays eligible.
            guard ext != "web" else { return false }
            if isDirectVideo || workshopRecordDeclaresVideo(record) { return true }
            return hasCachedUsableBake(for: record)
        }
    }

    private func matchesSchedulableFolder(_ itemFolderID: String?, for displayConfig: DisplaySchedulerConfig) -> Bool {
        guard let folderIDs = displayConfig.folderIDs else { return true }
        if folderIDs.isEmpty { return itemFolderID == nil }
        guard let itemFolderID else { return false }
        return folderIDs.contains(itemFolderID)
    }

    /// Subscribe lazily: no new singleton initialization dependencies or defaults
    /// reads in init. Published record edits include tombstones, folders and bakes.
    private func observeSchedulableLibraryChangesIfNeeded() {
        guard schedulableLibrarySubscriptions.isEmpty else { return }
        MediaLibraryService.shared.$downloadRecords.dropFirst().sink { [weak self] _ in
            self?.invalidateSchedulableItemAvailability()
        }.store(in: &schedulableLibrarySubscriptions)
        WallpaperLibraryService.shared.$downloadRecords.dropFirst().sink { [weak self] _ in
            self?.invalidateSchedulableItemAvailability()
        }.store(in: &schedulableLibrarySubscriptions)
    }

    private func invalidateSchedulableItemAvailability() {
        unavailableSchedulableItemRetryAfter.removeAll()
        bakedAvailabilityGeneration &+= 1
        bakedAvailabilityByRecordID.removeAll()
        pendingBakedAvailability.removeAll()
        isBakedAvailabilityRefreshScheduled = false
        objectWillChange.send()
    }

    private func isUnavailableSchedulableItem(_ itemID: String, now: Date = Date()) -> Bool {
        guard let retryAfter = unavailableSchedulableItemRetryAfter[itemID] else { return false }
        if retryAfter > now { return true }
        unavailableSchedulableItemRetryAfter.removeValue(forKey: itemID)
        return false
    }

    private func hasCachedUsableBake(for record: MediaDownloadRecord) -> Bool {
        guard let artifact = record.sceneBakeArtifact else { return false }
        let now = Date()
        if let cached = bakedAvailabilityByRecordID[record.id],
           cached.artifact == artifact, cached.expiresAt > now { return cached.isUsable }
        refreshBakedAvailabilityInBackground(recordID: record.id, artifact: artifact)
        // A persisted artifact pointer is not proof of usable playback. Unknown
        // and expired entries stay disabled until the background check completes.
        return false
    }

    private func refreshBakedAvailabilityInBackground(recordID: String, artifact: SceneBakeArtifact) {
        guard pendingBakedAvailability[recordID] != artifact else { return }
        pendingBakedAvailability[recordID] = artifact
        scheduleBakedAvailabilityRefreshIfNeeded()
    }

    private func scheduleBakedAvailabilityRefreshIfNeeded() {
        guard !isBakedAvailabilityRefreshScheduled, !pendingBakedAvailability.isEmpty else { return }
        isBakedAvailabilityRefreshScheduled = true
        let generation = bakedAvailabilityGeneration
        let lifetime = bakedAvailabilityLifetime
        // Coalesce all unknown entries encountered by this runloop's UI queries.
        // One serial batch avoids parallel reads and one publication avoids N
        // completions causing N full metadata rechecks for a large Workshop folder.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.bakedAvailabilityGeneration == generation else { return }
            let artifacts = self.pendingBakedAvailability
            Self.bakedAvailabilityQueue.async { [weak self] in
                var results: [String: (artifact: SceneBakeArtifact, isUsable: Bool)] = [:]
                for (recordID, artifact) in artifacts {
                    let isUsable = SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: artifact.videoPath))
                    results[recordID] = (artifact: artifact, isUsable: isUsable)
                }
                let checkedResults = results
                DispatchQueue.main.async {
                    guard let self, self.bakedAvailabilityGeneration == generation else { return }
                    self.isBakedAvailabilityRefreshScheduled = false
                    let expiresAt = Date().addingTimeInterval(lifetime)
                    for (recordID, result) in checkedResults where self.pendingBakedAvailability[recordID] == result.artifact {
                        self.pendingBakedAvailability.removeValue(forKey: recordID)
                        self.bakedAvailabilityByRecordID[recordID] = CachedBakedAvailability(
                            artifact: result.artifact, isUsable: result.isUsable, expiresAt: expiresAt
                        )
                    }
                    self.scheduleBakedAvailabilityRefreshIfNeeded()
                    self.objectWillChange.send()
                }
            }
        }
    }

    private var unresolvedDisplayConfig: DisplaySchedulerConfig {
        var fallback = DisplaySchedulerConfig.fromLegacy(config)
        fallback.isEnabled = false
        return fallback
    }

    func resolvedDisplayConfig(for screen: NSScreen) -> DisplaySchedulerConfig {
        if config.isGlobalDisplaySyncEnabled { return config.globalDisplayConfig }
        if let key = existingConfigScreenID(for: screen), let value = config.displayConfigs[key] {
            return value
        }
        // A reused address must never expose another physical display's folders.
        return unresolvedDisplayConfig
    }

    /// UI commands always carry a live address. Only the Helper resolves it to
    /// a stored owner; reading/rendering the settings UI must not mutate storage.
    func displayConfigScreenID(for screen: NSScreen) -> String {
        screen.wallpaperScreenIdentifier
    }

    func relinkDisplayConfigsForCurrentScreens() {
        guard BackgroundRuntimeRole.isHelper, canScheduleForCurrentScreens else { return }
        reconcileDisplayOwnership()
    }

    private enum RequiredSwitchMode {
        case onEnd
    }

    private func applyNextWallpaper(
        for screenID: String,
        requiredMode: RequiredSwitchMode?,
        overrideOrder: ScheduleOrder? = nil,
        preferImmediatePresentation: Bool = false
    ) {
        guard canScheduleForCurrentScreens else {
            if case .onEnd? = requiredMode { pendingOnEndSwitchScreenIDs.insert(screenID) }
            return
        }
        guard !isPreparingForProcessTermination else { return }
        if case .onEnd? = requiredMode, isManualWallpaperApplyInFlight(for: screenID) {
            print("\(logTag) Skipping on-end next for \(screenID): manual wallpaper setting in progress")
            return
        }
        // 手动“下一张”允许在锁屏标志异常时继续；自动 on-end 仍尊重锁屏状态。
        // screenIsUnlocked DistributedNotification 偶发丢失时，isScreenLocked 会永久卡死，
        // 因此丢弃的 on-end 事件记入 pendingOnEndSwitchScreenIDs，解锁后重放。
        if isScreenLocked {
            if requiredMode == nil {
                print("\(logTag) Manual next requested while isScreenLocked=true; force-clearing stuck lock flag")
                isScreenLocked = false
            } else {
                print("\(logTag) Skip next wallpaper for \(screenID): screen is locked (queued for replay after unlock)")
                pendingOnEndSwitchScreenIDs.insert(screenID)
                return
            }
        }
        guard let liveScreen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
            print("\(logTag) Skip next wallpaper: screen \(screenID) not found")
            return
        }
        guard !hasUnresolvedSavedOwner(for: liveScreen) else { return }
        let displayConfig = resolvedDisplayConfig(for: liveScreen)
        switch requiredMode {
        case .onEnd:
            guard displayConfig.isEnabled && displayConfig.isOnEndMode else {
                print("\(logTag) Skip on-end next for \(screenID): enabled=\(displayConfig.isEnabled) onEnd=\(displayConfig.isOnEndMode)")
                return
            }
            // 同一屏切换进行中 / 冷却中：吞掉重复 end 事件，避免“连着切两张”。
            // 冷却命中时必须恢复当前视频，否则 end observer 已 pause+seek 会停在 poster 上。
            if onEndSwitchInFlightScreens.contains(screenID) {
                print("\(logTag) Skip on-end next for \(screenID): switch already in flight")
                return
            }
            if let cooldownUntil = onEndSwitchCooldownUntilByScreen[screenID],
               Date() < cooldownUntil {
                print("\(logTag) Skip on-end next for \(screenID): within post-switch cooldown; resume current video")
                recoverCurrentVideoAfterFailedOnEndSwitch(for: screenID, requiredMode: requiredMode)
                return
            }
            onEndSwitchInFlightScreens.insert(screenID)
        case nil:
            break
        }

        guard isManagedLibraryAvailable(forceRefresh: true) else {
            print("\(logTag) Skip next wallpaper for \(screenID): managed library root unavailable")
            finishOnEndSwitch(for: screenID, requiredMode: requiredMode, applied: false)
            recoverCurrentVideoAfterFailedOnEndSwitch(for: screenID, requiredMode: requiredMode)
            return
        }

        let items = getSchedulableItems(for: displayConfig)
        guard !items.isEmpty else {
            print("\(logTag) Screen \(screenID): no schedulable items for next-wallpaper request (includeMedia=\(displayConfig.includeMedia) includeWallpapers=\(displayConfig.includeWallpapers) onEnd=\(displayConfig.isOnEndMode))")
            finishOnEndSwitch(for: screenID, requiredMode: requiredMode, applied: false)
            recoverCurrentVideoAfterFailedOnEndSwitch(for: screenID, requiredMode: requiredMode)
            return
        }

        let lastChangedItemID = lastChangedItemIDs[screenID]

        let order = overrideOrder ?? displayConfig.order
        // 优先消费预热时定下的粘性预约：保证子进程预热管线命中，
        // 播完→新视频首帧可见间隔从 ~1.3s 压到 ~0.4s。
        // 预约失效（已被手动切走 / 已从图库移除）则回落常规选择。
        let reservationKey = config.isGlobalDisplaySyncEnabled
            ? globalSchedulerStateKey
            : screenID
        var reservedItem: SchedulableItem?
        if let reserved = reservedNextOnEndItems.removeValue(forKey: reservationKey) {
            if reserved.id == lastChangedItemID {
                AppLogger.debug(.wallpaper, "onEnd 预约弃用：与当前项相同", metadata: ["item": reserved.fileURL.lastPathComponent])
            } else if !items.contains(where: { $0.id == reserved.id }) {
                AppLogger.debug(.wallpaper, "onEnd 预约弃用：已不在候选池", metadata: ["item": reserved.fileURL.lastPathComponent])
            } else {
                AppLogger.debug(.wallpaper, "onEnd 预约消费 ✓", metadata: [
                    "stateKey": reservationKey,
                    "item": reserved.fileURL.lastPathComponent
                ])
                reservedItem = reserved
                if order == .random {
                    var used = usedItemIDs[screenID] ?? Set()
                    used.insert(reserved.id)
                    usedItemIDs[screenID] = used
                    persistSchedulerState()
                }
            }
        }
        guard let item = reservedItem
            ?? selectNextItem(from: items, lastID: lastChangedItemID, screenID: screenID, order: order) else {
            print("\(logTag) Screen \(screenID): item selection returned nil for on-end mode")
            finishOnEndSwitch(for: screenID, requiredMode: requiredMode, applied: false)
            recoverCurrentVideoAfterFailedOnEndSwitch(for: screenID, requiredMode: requiredMode)
            return
        }
        lastSelectedSwitchTitle = item.title
        lastSwitchDispatched = true

        if case .onEnd? = requiredMode {
            // 播完即换接管该屏时取消正在跑的定时轮换，避免两路并发切同一屏互抢。
            cancelTimedRotation()
        }
        onEndSwitchTasks[screenID]?.cancel()
        let generation = onEndSwitchGeneration
        let task = Task { @MainActor in
            var didApply = false
            defer {
                if self.onEndSwitchGeneration == generation {
                    self.onEndSwitchTasks.removeValue(forKey: screenID)
                    self.finishOnEndSwitch(for: screenID, requiredMode: requiredMode, applied: didApply)
                    // Switching from video to Web/Scene needs a new fallback
                    // timer; the preceding video had no timed deadline.
                    if self.isRunning { self.scheduleNextChange() }
                }
            }
            guard !Task.isCancelled,
                  self.onEndSwitchGeneration == generation,
                  !self.isManualWallpaperApplyInFlight(for: screenID) else {
                return
            }
            print("\(logTag) Applying next wallpaper '\(item.title)' (\(item.fileURL.lastPathComponent)) to screen \(screenID)")
            let success = await applyItem(
                item,
                toScreenID: screenID,
                preferImmediatePresentation: preferImmediatePresentation
            )
            guard !Task.isCancelled,
                  self.onEndSwitchGeneration == generation,
                  !self.isManualWallpaperApplyInFlight(for: screenID) else {
                return
            }
            if success {
                didApply = true
                self.failedApplyRetryAfter.removeValue(forKey: screenID)
                self.lastChangeTimes[screenID] = Date()
                self.noteApplied(itemID: item.id, stateKey: screenID)
                self.persistSchedulerState()
                print("\(logTag) Applied next wallpaper '\(item.title)' to screen \(screenID)")
            } else {
                print("\(logTag) Failed to apply next wallpaper '\(item.title)' to screen \(screenID), trying next item")
                // 尝试其他可用项，避免因选中不支持的壁纸类型导致黑屏；
                // 限制单次 on-end 重试上限，防止系统级异常下无限遍历全库导致磁盘狂写。
                var remaining = items.filter { $0.id != item.id }
                var retryAttempts = 0
                let maxOnEndRetryAttempts = 3
                while !remaining.isEmpty && retryAttempts < maxOnEndRetryAttempts {
                    retryAttempts += 1
                    guard !Task.isCancelled,
                          self.onEndSwitchGeneration == generation,
                          !self.isManualWallpaperApplyInFlight(for: screenID) else {
                        return
                    }
                    guard let retryItem = selectNextItem(from: remaining, lastID: lastChangedItemID, screenID: screenID, order: order) else { break }
                    remaining.removeAll { $0.id == retryItem.id }
                    let retrySuccess = await applyItem(
                        retryItem,
                        toScreenID: screenID,
                        preferImmediatePresentation: preferImmediatePresentation
                    )
                    guard !Task.isCancelled,
                          self.onEndSwitchGeneration == generation,
                          !self.isManualWallpaperApplyInFlight(for: screenID) else {
                        return
                    }
                    if retrySuccess {
                        didApply = true
                        self.failedApplyRetryAfter.removeValue(forKey: screenID)
                        self.lastChangeTimes[screenID] = Date()
                        self.noteApplied(itemID: retryItem.id, stateKey: screenID)
                        self.persistSchedulerState()
                        print("\(logTag) Retry applied next wallpaper '\(retryItem.title)' to screen \(screenID)")
                        return
                    }
                    print("\(logTag) Retry failed for next wallpaper '\(retryItem.title)', trying next (\(retryAttempts)/\(maxOnEndRetryAttempts))")
                }
                print("\(logTag) Next-wallpaper retry budget exhausted for screen \(screenID), no wallpaper applied")
                self.failedApplyRetryAfter[screenID] = Date().addingTimeInterval(self.failedApplyRetryDelay)
                self.recoverCurrentVideoAfterFailedOnEndSwitch(for: screenID, requiredMode: requiredMode)
            }
        }
        onEndSwitchTasks[screenID] = task
    }

    private func finishOnEndSwitch(
        for screenID: String,
        requiredMode: RequiredSwitchMode?,
        applied: Bool
    ) {
        guard case .onEnd? = requiredMode else { return }
        onEndSwitchInFlightScreens.remove(screenID)
        // Only arm cooldown after a successful apply. Failed recovery should
        // allow the next real end event to try again immediately.
        if applied {
            onEndSwitchCooldownUntilByScreen[screenID] = Date().addingTimeInterval(onEndSwitchCooldown)
        } else {
            onEndSwitchCooldownUntilByScreen.removeValue(forKey: screenID)
        }
    }

    /// Global mode selects one candidate and commits it only after the
    /// coordinator has applied the same source to the full current screen set.
    private func applyNextGlobalWallpaper(
        requiredMode: RequiredSwitchMode?,
        overrideOrder: ScheduleOrder? = nil,
        preferImmediatePresentation: Bool = false
    ) {
        guard !isPreparingForProcessTermination else { return }
        guard canScheduleForCurrentScreens else {
            if case .onEnd? = requiredMode { pendingOnEndSwitchScreenIDs.insert(globalSchedulerStateKey) }
            return
        }
        if case .onEnd? = requiredMode, manualWallpaperApplyInFlight {
            print("\(logTag) Skipping global on-end rotation: manual wallpaper setting in progress")
            return
        }
        guard globalRotationTask == nil else {
            if requiredMode == nil, !activeGlobalRotationIsManual {
                pendingManualGlobalRotation = PendingManualGlobalRotation(
                    overrideOrder: overrideOrder,
                    preferImmediatePresentation: preferImmediatePresentation
                )
                lastSwitchDispatched = true
                print("\(logTag) Queued manual global next after in-flight rotation")
            } else {
                print("\(logTag) Global rotation already in flight; coalescing trigger")
            }
            return
        }
        // 锁屏时丢弃的 on-end 事件记入重放队列，解锁后由 drainPendingOnEndSwitches 恢复。
        guard !isScreenLocked || requiredMode == nil else {
            if case .onEnd? = requiredMode {
                pendingOnEndSwitchScreenIDs.insert(globalSchedulerStateKey)
            }
            return
        }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        let displayConfig = config.globalDisplayConfig
        if case .onEnd? = requiredMode,
           !(displayConfig.isEnabled && displayConfig.isOnEndMode) {
            return
        }
        if case .onEnd? = requiredMode,
           let cooldownUntil = globalOnEndSwitchCooldownUntil,
           Date() < cooldownUntil {
            print("\(logTag) Skip global on-end rotation: within post-switch cooldown")
            return
        }
        guard isManagedLibraryAvailable(forceRefresh: true) else {
            if case .onEnd? = requiredMode {
                VideoWallpaperManager.shared.resumeOnEndVideosAfterFailedGlobalSwitch(for: screens)
            }
            print("\(logTag) Skip global next wallpaper: managed library root unavailable")
            return
        }
        let items = getSchedulableItems(for: displayConfig)
        guard !items.isEmpty else {
            if case .onEnd? = requiredMode {
                VideoWallpaperManager.shared.resumeOnEndVideosAfterFailedGlobalSwitch(for: screens)
            }
            return
        }

        let order = overrideOrder ?? displayConfig.order
        guard let item = selectNextItem(
            from: items,
            lastID: lastChangedItemIDs[globalSchedulerStateKey],
            screenID: globalSchedulerStateKey,
            order: order
        ) else {
            return
        }
        lastSelectedSwitchTitle = item.title
        lastSwitchDispatched = true

        let generation = globalRotationGeneration
        let immediate = preferImmediatePresentation
        activeGlobalRotationIsManual = preferImmediatePresentation
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.globalRotationGeneration == generation {
                    self.globalRotationTask = nil
                    self.activeGlobalRotationIsManual = false
                    // Re-arm one-shot timer after any global batch (timed or on-end
                    // with web/scene fallback). Event-only modes get nextFire=nil.
                    if self.isRunning {
                        self.scheduleNextChange()
                    }
                    if let pending = self.pendingManualGlobalRotation {
                        self.pendingManualGlobalRotation = nil
                        if self.config.isGlobalDisplaySyncEnabled {
                            DispatchQueue.main.async { [weak self] in
                                self?.applyNextGlobalWallpaper(
                                    requiredMode: nil,
                                    overrideOrder: pending.overrideOrder,
                                    preferImmediatePresentation: pending.preferImmediatePresentation
                                )
                            }
                        }
                    }
                }
            }

            let success = await self.applyItemGlobally(
                item,
                to: screens,
                preferImmediatePresentation: immediate
            )
            guard !Task.isCancelled,
                  self.globalRotationGeneration == generation,
                  self.config.isGlobalDisplaySyncEnabled else {
                print("\(self.logTag) Ignoring superseded global rotation result")
                return
            }
            guard success else {
                if case .onEnd? = requiredMode {
                    VideoWallpaperManager.shared.resumeOnEndVideosAfterFailedGlobalSwitch(for: screens)
                } else {
                    self.failedApplyRetryAfter[self.globalSchedulerStateKey] =
                        Date().addingTimeInterval(self.failedApplyRetryDelay)
                    print("\(self.logTag) Global apply failed, retry in \(Int(self.failedApplyRetryDelay))s")
                }
                return
            }

            self.failedApplyRetryAfter.removeValue(forKey: self.globalSchedulerStateKey)
            self.lastChangeTimes[self.globalSchedulerStateKey] = Date()
            self.noteApplied(itemID: item.id, stateKey: self.globalSchedulerStateKey)
            if case .onEnd? = requiredMode {
                self.globalOnEndSwitchCooldownUntil = Date().addingTimeInterval(self.onEndSwitchCooldown)
            }
            self.persistSchedulerState()
        }
        globalRotationTask = task
    }

    /// An on-end rotation has already paused the current video. If no candidate can
    /// replace it, start that player again instead of leaving its window black.
    private func recoverCurrentVideoAfterFailedOnEndSwitch(
        for screenID: String,
        requiredMode: RequiredSwitchMode?
    ) {
        guard case .onEnd? = requiredMode,
              let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
            return
        }

        print("\(logTag) Restoring current video after failed on-end switch for screen \(screenID)")
        VideoWallpaperManager.shared.resumeOnEndVideoAfterFailedSwitch(for: screen)
    }

    @objc private func handleScreenLocked() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isScreenLocked = true
            self.cancelDispatchTimer()
            self.cancelTimedRotation()
            print("\(self.logTag) Screen locked, pausing scheduler")
        }
    }

    @objc private func handleScreenUnlocked() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isScreenLocked = false
            self.changeUnlockWallpapersIfNeeded()
            if self.isRunning {
                self.scheduleNextChange()
                print("\(self.logTag) Screen unlocked, resuming scheduler")
            }
        }
    }

    /// LockScreenWallpaperService 校正后的锁屏/唤醒状态（进程内通知）。
    /// 用于从「screenIsUnlocked 分布式通知丢失」的卡死中自愈：
    /// 服务侧有 250ms/750ms/1.5s 的 session 校正，状态比裸系统通知可靠。
    @objc private func handleLockScreenPlaybackStateDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let userInfo = notification.userInfo
            let locked = (userInfo?[LockScreenWallpaperService.lockedUserInfoKey] as? Bool)
                ?? LockScreenWallpaperService.shared.playbackState.isScreenLocked
            guard locked != self.isScreenLocked else { return }
            if locked {
                self.isScreenLocked = true
                self.cancelDispatchTimer()
                self.cancelTimedRotation()
                print("\(self.logTag) Playback state: screen locked, pausing scheduler")
            } else {
                self.isScreenLocked = false
                print("\(self.logTag) Playback state: screen unlocked (healing scheduler state)")
                self.drainPendingOnEndSwitches()
                self.changeUnlockWallpapersIfNeeded()
                if self.isRunning {
                    self.scheduleNextChange()
                }
            }
        }
    }

    /// 重放锁屏期间被丢弃的「播完即换」事件。
    /// 观察者在事件触发时已经 pause + seek(0)，如果只丢弃不重放，
    /// 对应屏幕会永远停在封面帧上（动态锁屏用户频繁锁屏时极易命中）。
    private func drainPendingOnEndSwitches() {
        guard canScheduleForCurrentScreens, !isScreenLocked,
              !pendingOnEndSwitchScreenIDs.isEmpty else { return }
        let liveIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier)).union([globalSchedulerStateKey])
        let screenIDs = pendingOnEndSwitchScreenIDs.intersection(liveIDs)
        pendingOnEndSwitchScreenIDs.subtract(screenIDs)
        if let globalIndex = screenIDs.firstIndex(of: globalSchedulerStateKey) {
            var perScreen = screenIDs
            perScreen.remove(at: globalIndex)
            if config.isGlobalDisplaySyncEnabled {
                print("\(logTag) Replaying global on-end switch dropped while locked")
                applyNextGlobalWallpaper(requiredMode: .onEnd)
            }
            for screenID in perScreen.sorted() {
                print("\(logTag) Replaying on-end switch dropped while locked for \(screenID)")
                applyNextWallpaper(for: screenID, requiredMode: .onEnd)
            }
            return
        }
        for screenID in screenIDs.sorted() {
            print("\(logTag) Replaying on-end switch dropped while locked for \(screenID)")
            applyNextWallpaper(for: screenID, requiredMode: .onEnd)
        }
    }

    /// 自愈：若 unlock 通知丢失导致 isScreenLocked 卡死，调度定时器路径可主动恢复。
    private func clearStuckScreenLockIfNeeded(source: String) {
        guard isScreenLocked else { return }
        // 用户能点到状态栏菜单 / 定时器在跑，说明会话通常已解锁。
        isScreenLocked = false
        print("\(logTag) Self-healed stuck isScreenLocked via \(source)")
    }

    @objc private func handleSystemWillSleep() {
        isSystemSleeping = true
        beginScreenArrangementChange()
    }

    @objc private func handleSystemDidWake() {
        isSystemSleeping = false
        handleScreenParametersChanged()
    }

    private func beginScreenArrangementChange() {
        pendingCleanupWorkItem?.cancel()
        screenChangeGeneration &+= 1
        isScreenArrangementSettling = true
        cancelDispatchTimer()
        cancelTimedRotation()
        if unlockRotationTask != nil { pendingUnlockSwitch = true }
        unlockRotationTask?.cancel()
        unlockRotationTask = nil
        pendingOnEndSwitchScreenIDs.formUnion(onEndSwitchInFlightScreens)
        onEndSwitchGeneration &+= 1
        for task in onEndSwitchTasks.values { task.cancel() }
        onEndSwitchTasks.removeAll()
        onEndSwitchInFlightScreens.removeAll()
        if globalRotationTask != nil, config.globalDisplayConfig.isOnEndMode {
            pendingOnEndSwitchScreenIDs.insert(globalSchedulerStateKey)
        }
        globalRotationGeneration &+= 1
        globalRotationTask?.cancel()
        globalRotationTask = nil
    }

    @objc private func handleScreenParametersChanged() {
        // Gate synchronously: an already queued timer must not run between the
        // screen notification and an async main-queue hop.
        beginScreenArrangementChange()
        guard !isSystemSleeping, !isPreparingForProcessTermination else { return }
        let generation = screenChangeGeneration
        let workItem = DispatchWorkItem { [weak self] in
            self?.awaitStableScreenArrangementThenProcess(generation: generation, attempt: 0)
        }
        pendingCleanupWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    private func awaitStableScreenArrangementThenProcess(generation: UInt64, attempt: Int) {
        let snapshot = Self.screenArrangementSnapshot()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, self.screenChangeGeneration == generation,
                  !self.isSystemSleeping, !self.isPreparingForProcessTermination else { return }
            if !snapshot.isEmpty, Self.screenArrangementSnapshot() == snapshot {
                self.isScreenArrangementSettling = false
                self.pendingSettledScreenReconcile = false
                self.pendingSettledScreenReconcileAttempts = 0
                self.processSettledScreenChange()
            } else if attempt >= Self.maxScreenArrangementSamples {
                // 外接屏协商 / 唤醒风暴实测可持续 8~12 个采样周期。继续递归会让
                // isScreenArrangementSettling 永久为 true，canScheduleForCurrentScreens
                // 随之永久为 false，所有轮换 / 解锁切换停摆（2026-10-17 日志：
                // 13:46 与 16:01 两轮连续 screen parameters changed）。
                // 这里只解冻调度，配置迁移交给带退避的稳定复核，避免抖动中错配。
                let current = Self.screenArrangementSnapshot()
                self.isScreenArrangementSettling = false
                self.pendingSettledScreenReconcile = true
                self.pendingSettledScreenReconcileAttempts = 0
                if self.isRunning { self.scheduleNextChange() }
                AppLogger.error(.wallpaper, "Screen arrangement unstable past sampling limit; scheduler resumed with deferred reconcile", metadata: [
                    "attempt": attempt,
                    "screens": current.joined(separator: " | ")
                ])
                self.retryDeferredScreenReconcile(generation: generation, snapshot: current)
            } else {
                self.awaitStableScreenArrangementThenProcess(generation: generation, attempt: attempt + 1)
            }
        }
    }

    /// 超限放行后仍要收敛配置：每 5s 复核一次快照，连续一致才执行迁移；最多 3 次。
    private func retryDeferredScreenReconcile(generation: UInt64, snapshot: [String]) {
        guard pendingSettledScreenReconcile else { return }
        guard pendingSettledScreenReconcileAttempts < 3 else {
            pendingSettledScreenReconcile = false
            AppLogger.error(.wallpaper, "Deferred screen reconcile abandoned after retries", metadata: [
                "screens": snapshot.joined(separator: " | ")
            ])
            return
        }
        pendingSettledScreenReconcileAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.pendingSettledScreenReconcile,
                  self.screenChangeGeneration == generation,
                  !self.isSystemSleeping, !self.isPreparingForProcessTermination else { return }
            let current = Self.screenArrangementSnapshot()
            if !snapshot.isEmpty, current == snapshot {
                self.pendingSettledScreenReconcile = false
                self.pendingSettledScreenReconcileAttempts = 0
                self.isScreenArrangementSettling = false
                self.processSettledScreenChange()
            } else {
                self.retryDeferredScreenReconcile(generation: generation, snapshot: current)
            }
        }
    }

    private static func screenArrangementSnapshot() -> [String] {
        NSScreen.screens.map { screen in
            "\(screen.wallpaperScreenIdentifier)|\(screen.schedulerConfigFingerprint)|\(screen.frame)|\(screen.backingScaleFactor)"
        }.sorted()
    }

    private func processSettledScreenChange() {
        reconcileDisplayOwnership()
        cleanupOrphanedScreenState()
        seedMissingLastChangeTimesIfNeeded()
        if !isScreenLocked {
            drainPendingOnEndSwitches()
            if pendingUnlockSwitch {
                pendingUnlockSwitch = false
                changeUnlockWallpapersIfNeeded()
            }
        }
        if isRunning { scheduleNextChange() }
        else if shouldStartAfterDisplayRestore, hasAnyEnabledDisplay { start() }
    }

    @objc private func handleManagedLibraryChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.managedLibraryRootAvailability = nil
            self.unavailableLibraryRetryUntil = nil
            self.lastRootAvailabilityRefreshAt = nil
            self.invalidateSchedulableItemAvailability()
            if self.isRunning {
                self.scheduleNextChange()
            }
        }
    }

    private func cleanupOrphanedScreenState() {
        var currentScreenIDs = Set(NSScreen.screens.map { $0.wallpaperScreenIdentifier })
        currentScreenIDs.insert(globalSchedulerStateKey)
        // Disconnection during long sleep is temporary. Keep the physical
        // owner's random history/deadline until that monitor returns.
        currentScreenIDs.formUnion(config.displayConfigs.keys)
        currentScreenIDs.formUnion(displayFingerprints.keys)

        // 清理 lastChangedItemIDs
        let orphanedChangedItemIDs = Set(lastChangedItemIDs.keys).subtracting(currentScreenIDs)
        for screenID in orphanedChangedItemIDs {
            lastChangedItemIDs.removeValue(forKey: screenID)
        }

        // 清理 lastChangeTimes
        let orphanedChangeTimes = Set(lastChangeTimes.keys).subtracting(currentScreenIDs)
        for screenID in orphanedChangeTimes {
            lastChangeTimes.removeValue(forKey: screenID)
        }

        let orphanedRetryKeys = Set(failedApplyRetryAfter.keys).subtracting(currentScreenIDs)
        for screenID in orphanedRetryKeys {
            failedApplyRetryAfter.removeValue(forKey: screenID)
        }

        // 清理 usedItemIDs
        let orphanedUsedItemIDs = Set(usedItemIDs.keys).subtracting(currentScreenIDs)
        for screenID in orphanedUsedItemIDs {
            usedItemIDs.removeValue(forKey: screenID)
        }

        // 持久化清理后的状态
        if !orphanedChangedItemIDs.isEmpty || !orphanedChangeTimes.isEmpty || !orphanedUsedItemIDs.isEmpty {
            persistSchedulerState()
            saveConfig()
            let allOrphaned = orphanedChangedItemIDs.union(orphanedChangeTimes).union(orphanedUsedItemIDs)
            print("\(logTag) Cleaned up orphaned state for \(allOrphaned.count) disconnected screen(s): \(allOrphaned)")
        }
    }

    private func savedDisplayFingerprints() -> [String: String] {
        var saved = displayFingerprints
        for (key, value) in config.displayConfigs {
            if let fingerprint = value.displayFingerprint { saved[key] = fingerprint }
        }
        return saved
    }

    private func displayOwnershipBindings(allowRelativeRank: Bool) -> [String: String] {
        let screens = NSScreen.screens.map {
            (id: $0.wallpaperScreenIdentifier, fingerprint: $0.schedulerConfigFingerprint)
        }
        let fingerprints = savedDisplayFingerprints()
        var bindings = WallpaperScreenIdentity.schedulerBindings(
            fingerprints: fingerprints, screens: screens, allowRelativeRank: allowRelativeRank
        )
        // Live screens that still carry their own stored config must resolve even
        // when the saved topology no longer matches the live one. 9d09cc15 made
        // schedulerBindings require `saved.count == live.count`; disconnecting any
        // historical display (cleanupOrphanedScreenState deliberately keeps its
        // records) then emptied the whole binding map, so every per-display write
        // was silently dropped by canonicalDisplayConfigScreenID and auto-switch
        // was blocked by hasUnresolvedSavedOwner.
        for screen in screens where !bindings.values.contains(screen.id) {
            // Exact fingerprint: a saved record whose fingerprint equals this live
            // screen belongs to it, even under a reused NSScreenNumber. Duplicate
            // records for the same physical display ("4"/"5" same serial) resolve
            // to the smallest key so repeated calls stay deterministic.
            let exactSavedKeys = fingerprints
                .filter {
                    $0.value == screen.fingerprint
                        && config.displayConfigs[$0.key] != nil
                        && bindings[$0.key] == nil
                }
                .keys.sorted()
            // Prefer the record that already carries this live ID; only fall back
            // to the smallest key when the ID itself changed across a reboot.
            let preferredSavedKey = exactSavedKeys.contains(screen.id) ? screen.id : exactSavedKeys.first
            if let savedKey = preferredSavedKey {
                bindings[savedKey] = screen.id
                if loggedExactFingerprintOwners.insert(screen.id).inserted {
                    AppLogger.info(.wallpaper, "Scheduler owner accepted by exact fingerprint", metadata: [
                        "liveID": screen.id,
                        "savedKey": savedKey,
                        "fingerprint": screen.fingerprint
                    ])
                }
                continue
            }
            // Legacy installs predating physical fingerprints: accept only when
            // no other record claims the same hardware (reused IDs fail closed).
            if fingerprints[screen.id] == nil, config.displayConfigs[screen.id] != nil {
                let hardware = WallpaperScreenIdentity.schedulerHardwareKey(screen.fingerprint)
                let claimsSameHardware = fingerprints.values.contains {
                    WallpaperScreenIdentity.schedulerHardwareKey($0) == hardware
                }
                if !claimsSameHardware { bindings[screen.id] = screen.id }
            }
        }
        return bindings
    }

    private func existingConfigScreenID(for screen: NSScreen) -> String? {
        let bindings = displayOwnershipBindings(allowRelativeRank: !isScreenArrangementSettling)
        return bindings.first {
            $0.value == screen.wallpaperScreenIdentifier && config.displayConfigs[$0.key] != nil
        }?.key
    }

    private func hasUnresolvedSavedOwner(for screen: NSScreen) -> Bool {
        guard !config.isGlobalDisplaySyncEnabled, existingConfigScreenID(for: screen) == nil else { return false }
        let hardware = WallpaperScreenIdentity.schedulerHardwareKey(screen.schedulerConfigFingerprint)
        return savedDisplayFingerprints().values.contains {
            WallpaperScreenIdentity.schedulerHardwareKey($0) == hardware
        }
    }

    /// Config, fingerprints and every scheduler state map use one immutable
    /// relocation plan. Removing/inserting records one by one destroys cycles.
    private func reconcileDisplayOwnership() {
        let screens = NSScreen.screens
        let fingerprints = savedDisplayFingerprints()
        let bindings = displayOwnershipBindings(allowRelativeRank: !isScreenArrangementSettling)
        let keys = Set(config.displayConfigs.keys).union(fingerprints.keys)
            .union(lastChangedItemIDs.keys).union(lastChangeTimes.keys).union(usedItemIDs.keys)
            .union(failedApplyRetryAfter.keys).union(userSuppressedScreenIDs)
            .union(pendingOnEndSwitchScreenIDs).union(onEndSwitchCooldownUntilByScreen.keys)
            .subtracting([globalSchedulerStateKey])
        let relocations = WallpaperScreenIdentity.schedulerRelocations(
            keys: keys, bindings: bindings, liveIDs: Set(screens.map(\.wallpaperScreenIdentifier))
        )
        var nextConfig = config
        nextConfig.displayConfigs = WallpaperScreenIdentity.relocatingSchedulerValues(config.displayConfigs, using: relocations)
        var nextFingerprints = WallpaperScreenIdentity.relocatingSchedulerValues(fingerprints, using: relocations)
        for (oldKey, liveID) in bindings {
            guard let screen = screens.first(where: { $0.wallpaperScreenIdentifier == liveID }) else { continue }
            nextFingerprints[liveID] = screen.schedulerConfigFingerprint
            nextConfig.displayConfigs[liveID]?.displayFingerprint = screen.schedulerConfigFingerprint
            if oldKey != liveID {
                // Exported diagnostics currently retain only error-level entries.
                // Emit once per actual move, not on every timer/snapshot.
                AppLogger.error(.wallpaper, "Scheduler display ownership relinked", metadata: [
                    "from": oldKey, "to": liveID, "display": screen.localizedName,
                    "fingerprint": screen.schedulerConfigFingerprint,
                    "folders": nextConfig.displayConfigs[liveID]?.folderIDs?.joined(separator: ",") ?? "all"
                ])
            }
        }
        lastChangedItemIDs = WallpaperScreenIdentity.relocatingSchedulerValues(lastChangedItemIDs, using: relocations)
        lastChangeTimes = WallpaperScreenIdentity.relocatingSchedulerValues(lastChangeTimes, using: relocations)
        usedItemIDs = WallpaperScreenIdentity.relocatingSchedulerValues(usedItemIDs, using: relocations)
        failedApplyRetryAfter = WallpaperScreenIdentity.relocatingSchedulerValues(failedApplyRetryAfter, using: relocations)
        onEndSwitchCooldownUntilByScreen = WallpaperScreenIdentity.relocatingSchedulerValues(onEndSwitchCooldownUntilByScreen, using: relocations)
        userSuppressedScreenIDs = Set(userSuppressedScreenIDs.map { relocations[$0] ?? $0 })
        pendingOnEndSwitchScreenIDs = Set(pendingOnEndSwitchScreenIDs.map { relocations[$0] ?? $0 })
        displayFingerprints = nextFingerprints
        config = nextConfig
        persistSchedulerState()
        persistUserSuppressedScreens()
        saveConfig()
    }

    /// 延迟恢复保存的调度配置与运行状态
    func restoreSavedConfig() {
        guard BackgroundRuntimeRole.isHelper else { return }

        loadConfig()
        loadDisplayFingerprints()
        restoreSchedulerState()
        // Import the old sidecar once, before any save can replace its evidence.
        for key in config.displayConfigs.keys where config.displayConfigs[key]?.displayFingerprint == nil {
            config.displayConfigs[key]?.displayFingerprint = displayFingerprints[key]
        }
        restoreUserSuppressedScreensIfNeeded()
        shouldStartAfterDisplayRestore = config.isGlobalDisplaySyncEnabled
            ? config.globalDisplayConfig.isEnabled
            : config.displayConfigs.values.contains(where: \.isEnabled)
        AppLogger.error(.wallpaper, "Scheduler restoring display ownership", metadata: [
            "saved": savedDisplayFingerprints().sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: " | "),
            "current": Self.screenArrangementSnapshot().joined(separator: " | ")
        ])
        handleScreenParametersChanged()
        if hasAnyEnabledDisplay {
            start()
        }
    }

    /// 恢复随机一轮状态与上次切换时间，确保应用重启后随机不重复、间隔不立即触发
    private func restoreSchedulerState() {
        if let data = WaifuXPreferences.shared.data(forKey: usedItemIDsKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            usedItemIDs = decoded.mapValues { Set($0) }
        }
        if let data = WaifuXPreferences.shared.data(forKey: lastChangeTimesKey),
           let decoded = try? PropertyListDecoder().decode([String: Date].self, from: data) {
            lastChangeTimes = decoded
        }
        if let data = WaifuXPreferences.shared.data(forKey: lastChangedItemIDsKey),
           let decoded = try? PropertyListDecoder().decode([String: String].self, from: data) {
            lastChangedItemIDs = decoded
            for (stateKey, itemID) in decoded where rotationHistoryByStateKey[stateKey] == nil {
                rotationHistoryByStateKey[stateKey] = [itemID]
            }
        }
    }

    private func persistSchedulerState() {
        let encodableUsed = usedItemIDs.mapValues { Array($0) }
        if let data = try? JSONEncoder().encode(encodableUsed) {
            WaifuXPreferences.shared.set(data, forKey: usedItemIDsKey)
        }
        if let data = try? PropertyListEncoder().encode(lastChangeTimes) {
            WaifuXPreferences.shared.set(data, forKey: lastChangeTimesKey)
        }
        if let data = try? PropertyListEncoder().encode(lastChangedItemIDs) {
            WaifuXPreferences.shared.set(data, forKey: lastChangedItemIDsKey)
        }
    }

    /// 用户开始应用壁纸前调用：取消已经排队/在途的自动切换，避免它在用户操作
    /// 期间覆盖手动选择。成功/失败后的时间状态由 completeManualWallpaperApply 处理。
    @MainActor
    func beginManualWallpaperApply(forScreenIDs targetScreenIDs: Set<String>? = nil) async {
        if BackgroundRuntimeRole.isRemoteUI {
            // UI 进程调用过 begin/complete，但事务门只活在 Helper 里；
            // 缺这条转发时 Helper 永远不置起 manualWallpaperApplyInFlight，
            // 定时 tick 有机会在用户手动设置过程中覆盖选择。
            let payload: [String: Any]
            if let targetScreenIDs, !targetScreenIDs.isEmpty {
                payload = ["screenIDs": Array(targetScreenIDs)]
            } else {
                payload = [:]
            }
            _ = try? await BackgroundRuntimeBridge.request("scheduler.beginManualApply", payload)
            return
        }
        guard BackgroundRuntimeRole.isHelper else { return }

        let scopedIDs: Set<String>? = (!config.isGlobalDisplaySyncEnabled && targetScreenIDs?.isEmpty == false)
            ? targetScreenIDs
            : nil

        var tasksToDrain: [Task<Void, Never>] = []
        if let unlockRotationTask { tasksToDrain.append(unlockRotationTask) }
        unlockRotationTask = nil
        pendingUnlockSwitch = false
        if let timedRotationTask {
            tasksToDrain.append(timedRotationTask)
        }
        if let globalRotationTask {
            tasksToDrain.append(globalRotationTask)
        }
        if let displayModeTransitionTask {
            tasksToDrain.append(displayModeTransitionTask)
        }

        manualWallpaperApplyInFlight = true
        manualWallpaperApplyScreenIDs = scopedIDs
        cancelDispatchTimer()
        cancelTimedRotation()

        globalRotationGeneration &+= 1
        globalRotationTask?.cancel()
        globalRotationTask = nil
        activeGlobalRotationIsManual = false
        pendingManualGlobalRotation = nil
        displayModeTransitionGeneration &+= 1
        displayModeTransitionTask?.cancel()
        displayModeTransitionTask = nil

        if let scopedIDs {
            for id in scopedIDs {
                pendingOnEndSwitchScreenIDs.remove(id)
                if let task = onEndSwitchTasks.removeValue(forKey: id) {
                    tasksToDrain.append(task)
                }
                onEndSwitchInFlightScreens.remove(id)
                onEndSwitchCooldownUntilByScreen.removeValue(forKey: id)
            }
        } else {
            tasksToDrain.append(contentsOf: onEndSwitchTasks.values)
            pendingOnEndSwitchScreenIDs.removeAll()
            onEndSwitchGeneration &+= 1
            onEndSwitchTasks.removeAll()
            onEndSwitchInFlightScreens.removeAll()
            onEndSwitchCooldownUntilByScreen.removeAll()
            globalOnEndSwitchCooldownUntil = nil
        }

        for task in tasksToDrain {
            task.cancel()
            await task.value
        }

        print("\(logTag) Manual wallpaper apply started; auto-switch work cancelled")
    }

    /// 用户壁纸应用完成后调用：成功时按当前调度模式重置对应状态，失败时仅恢复
    /// 调度器，不把一次失败的手动操作误记成最近一次壁纸切换。
    @MainActor
    func completeManualWallpaperApply(success: Bool, screenIDs: Set<String>) {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send("scheduler.completeManualApply", [
                "success": success,
                "screenIDs": Array(screenIDs)
            ])
            return
        }
        guard BackgroundRuntimeRole.isHelper else { return }

        manualWallpaperApplyInFlight = false
        manualWallpaperApplyScreenIDs = nil
        guard success else {
            if isRunning {
                scheduleNextChange()
            }
            print("\(logTag) Manual wallpaper apply failed; auto-switch timers restored")
            return
        }

        let now = Date()
        if config.isGlobalDisplaySyncEnabled {
            lastChangeTimes[globalSchedulerStateKey] = now
            failedApplyRetryAfter.removeValue(forKey: globalSchedulerStateKey)
        } else {
            let currentScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
            let targetIDs = screenIDs.isEmpty
                ? currentScreenIDs
                : screenIDs.intersection(currentScreenIDs)
            for screenID in targetIDs {
                lastChangeTimes[screenID] = now
                failedApplyRetryAfter.removeValue(forKey: screenID)
            }
        }
        persistSchedulerState()
        if isRunning {
            scheduleNextChange()
        }
        print("\(logTag) Manual wallpaper applied; auto-switch timers reset")
    }

    // MARK: - Control

    func start() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.start", [:]); return }

        guard !isPreparingForProcessTermination else { return }
        guard !isRunning else { return }
        shouldStartAfterDisplayRestore = false
        isRunning = true
        // Anchor missing last-change times so the first switch waits a full interval
        // (matches previous repeating-timer behavior) instead of firing immediately.
        seedMissingLastChangeTimesIfNeeded()
        restoreUserSuppressedScreensIfNeeded()
        scheduleNextChange()
        saveConfig()
        let delayDesc: String
        if let next = nextTimerFireDate(from: Date()) {
            delayDesc = String(format: "%.1fs", max(0, next.timeIntervalSinceNow))
        } else {
            delayDesc = "none (event-driven)"
        }
        print("\(logTag) Started. Next check: \(delayDesc)")
    }

    /// When a timed display has never recorded a switch, treat "now" as the start
    /// of the interval so enabling auto-switch does not instantly replace the wallpaper.
    private func seedMissingLastChangeTimesIfNeeded(now: Date = Date()) {
        guard canScheduleForCurrentScreens else { return }
        var didSeed = false
        if config.isGlobalDisplaySyncEnabled {
            if timedIntervalSeconds(for: config.globalDisplayConfig) != nil,
               lastChangeTimes[globalSchedulerStateKey] == nil {
                lastChangeTimes[globalSchedulerStateKey] = now
                didSeed = true
            }
        } else {
            for screen in NSScreen.screens {
                let screenID = screen.wallpaperScreenIdentifier
                let displayConfig = resolvedDisplayConfig(for: screen)
                guard timedIntervalSeconds(for: displayConfig) != nil else { continue }
                guard lastChangeTimes[screenID] == nil else { continue }
                lastChangeTimes[screenID] = now
                didSeed = true
            }
        }
        if didSeed {
            persistSchedulerState()
        }
    }

    // MARK: - 手动关闭抑制

    /// 从 UserDefaults 恢复抑制标记（跨启动保持「用户主动关闭」语义）。
    private func restoreUserSuppressedScreensIfNeeded() {
        guard userSuppressedScreenIDs.isEmpty else { return }
        if let ids = WaifuXPreferences.shared.stringArray(forKey: userSuppressedScreensKey) {
            userSuppressedScreenIDs = Set(ids)
        }
    }

    private func persistUserSuppressedScreens() {
        WaifuXPreferences.shared.set(Array(userSuppressedScreenIDs), forKey: userSuppressedScreensKey)
    }

    /// 该屏被抑制时：若已有活跃动态壁纸（用户手动开启/设置）则解除抑制并返回 false，否则返回 true。
    private func isSuppressedForScheduling(screen: NSScreen, stateKey: String) -> Bool {
        guard userSuppressedScreenIDs.contains(stateKey) else { return false }
        let live = VideoWallpaperManager.shared.hasActiveWallpaper(on: screen)
            || WallpaperEngineXBridge.shared.hasLivePresentation(on: screen)
        if live {
            userSuppressedScreenIDs.remove(stateKey)
            persistUserSuppressedScreens()
            print("\(logTag) Auto-switch suppression lifted for screen \(stateKey): wallpaper live again")
            return false
        }
        return true
    }

    /// 用户手动关闭壁纸后调用：抑制该屏的定时轮换，防止调度器把刚关掉的壁纸自动拉起。
    func suppressAutoSwitch(forScreen screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.suppressAutoSwitch", ["screen": screen]); return }

        userSuppressedScreenIDs.insert(screen.wallpaperScreenIdentifier)
        persistUserSuppressedScreens()
        print("\(logTag) Auto-switch suppressed by manual stop: \(screen.localizedName)")
    }

    /// 全局同步模式下手动关闭后抑制全局轮换入口。
    func suppressAutoSwitchGlobally() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.suppressAutoSwitchGlobally", [:]); return }

        userSuppressedScreenIDs.insert(globalSchedulerStateKey)
        persistUserSuppressedScreens()
        print("\(logTag) Global auto-switch suppressed by manual stop")
    }

    func stop() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.stop", [:]); return }

        cancelDispatchTimer()
        cancelTimedRotation()
        shouldStartAfterDisplayRestore = false
        unlockRotationTask?.cancel()
        unlockRotationTask = nil
        pendingUnlockSwitch = false
        failedApplyRetryAfter.removeAll()
        isRunning = false
        saveConfig()
        // 停止时保留持久化状态，以便重新启用时继续上轮随机进度
        persistSchedulerState()
        print("\(logTag) Stopped.")
    }

    /// Teardown is permanent for this Helper process. Ordinary stop/start is
    /// also used by configuration changes and must remain reusable.
    func prepareForProcessTermination() {
        guard BackgroundRuntimeRole.isHelper, !isPreparingForProcessTermination else { return }
        isPreparingForProcessTermination = true
        unlockRotationTask?.cancel()
        unlockRotationTask = nil
        globalRotationGeneration &+= 1
        globalRotationTask?.cancel()
        globalRotationTask = nil
        activeGlobalRotationIsManual = false
        pendingManualGlobalRotation = nil
        displayModeTransitionGeneration &+= 1
        displayModeTransitionTask?.cancel()
        displayModeTransitionTask = nil
        onEndSwitchGeneration &+= 1
        for task in onEndSwitchTasks.values { task.cancel() }
        onEndSwitchTasks.removeAll()
        onEndSwitchInFlightScreens.removeAll()
        pendingOnEndSwitchScreenIDs.removeAll()
        pendingCleanupWorkItem?.cancel()
        pendingCleanupWorkItem = nil
        stop()
    }

    /// 手动设置壁纸后调用：重置该屏幕的调度计时器，避免刚设置完就被自动切换覆盖。
    /// - Parameters:
    ///   - screenID: 被手动设置壁纸的屏幕标识符；nil 表示重置所有屏幕。
    ///   - itemID: 刚应用的调度项 ID（`wp_dl_*` / `media_dl_*`）。给了就记进轮换历史，
    ///     否则「上一张」只认得调度器自动切过的项，手动换的壁纸永远回不去。
    func notifyManualWallpaperChange(screenID: String? = nil, itemID: String? = nil) {
        if BackgroundRuntimeRole.isRemoteUI {
            var payload: [String: Any] = ["screenID": screenID]
            if let itemID { payload["itemID"] = itemID }
            BackgroundRuntimeBridge.send("scheduler.notifyManualWallpaperChange", payload)
            return
        }

        manualWallpaperApplyInFlight = false
        manualWallpaperApplyScreenIDs = nil
        cancelTimedRotation()
        let now = Date()
        if config.isGlobalDisplaySyncEnabled {
            lastChangeTimes[globalSchedulerStateKey] = now
            failedApplyRetryAfter.removeValue(forKey: globalSchedulerStateKey)
            if let itemID { noteApplied(itemID: itemID, stateKey: globalSchedulerStateKey) }
        } else if let screenID = screenID {
            lastChangeTimes[screenID] = now
            failedApplyRetryAfter.removeValue(forKey: screenID)
            if let itemID { noteApplied(itemID: itemID, stateKey: screenID) }
        } else {
            let screenIDs = NSScreen.screens.map(\.wallpaperScreenIdentifier)
            for id in screenIDs {
                lastChangeTimes[id] = now
                failedApplyRetryAfter.removeValue(forKey: id)
                if let itemID { noteApplied(itemID: itemID, stateKey: id) }
            }
        }
        persistSchedulerState()
        // 重启定时器以确保从现在开始重新计时
        if isRunning {
            scheduleNextChange()
        }
        objectWillChange.send()
        print("\(logTag) Manual wallpaper change notified, timer reset")
    }

    func updateConfig(_ newConfig: SchedulerConfig) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateConfig", ["newConfig": try! JSONEncoder().encode(newConfig)]); return }

        // 根据各屏启用的内容类型校验 folderIDs：移除属于已关闭类型
        // 的文件夹 ID。若全部失效则回退为 nil（全部），避免文件夹过滤把候选清空导致自动更换失效。
        var validated = newConfig
        for screenID in validated.displayConfigs.keys {
            guard var dc = validated.displayConfigs[screenID] else { continue }
            // Disconnected external libraries are not deleted folders. A general
            // save must preserve each display's explicit selection across reboot.
            if dc.includeWallpapers == config.displayConfigs[screenID]?.includeWallpapers,
               dc.includeMedia == config.displayConfigs[screenID]?.includeMedia { continue }
            let pruned = validatedFolderIDs(dc.folderIDs, displayConfig: dc)
            if pruned != dc.folderIDs {
                dc.folderIDs = pruned
                validated.displayConfigs[screenID] = dc
            }
        }
        validated.globalDisplayConfig.folderIDs = validatedFolderIDs(
            validated.globalDisplayConfig.folderIDs,
            displayConfig: validated.globalDisplayConfig
        )
        config = validated
        saveConfig()
        if isRunning {
            stop()
        }
        if hasAnyEnabledDisplay {
            start()
        }
    }

    /// 校验 folderIDs 是否仍属于当前启用的内容类型。
    /// - 已删除（在两类文件夹存储中均查不到）的 ID 一并剔除。
    /// - 全部失效时返回 nil（等价于"全部"），避免空过滤把候选清空。
    private func validatedFolderIDs(_ folderIDs: [String]?, displayConfig: DisplaySchedulerConfig) -> [String]? {
        guard let folderIDs, !folderIDs.isEmpty else { return folderIDs }
        let includeWallpapers = displayConfig.includeWallpapers
        let includeMedia = displayConfig.includeMedia
        let store = LibraryFolderStore.shared
        let filtered = folderIDs.filter { id in
            let isWallpaperFolder = store.folder(withID: id, contentType: .wallpaper) != nil
            let isMediaFolder = store.folder(withID: id, contentType: .media) != nil
            if isWallpaperFolder { return includeWallpapers }
            if isMediaFolder { return includeMedia }
            return false // 未知/已删除 ID
        }
        return filtered.isEmpty ? nil : filtered
    }

    /// 是否有至少一个显示器开启了自动更换
    private var hasAnyEnabledDisplay: Bool {
        if config.isGlobalDisplaySyncEnabled {
            return config.globalDisplayConfig.isEnabled
                && !NSScreen.screens.isEmpty
        }
        return NSScreen.screens.contains { screen in
            resolvedDisplayConfig(for: screen).isEnabled
        }
    }

    // MARK: - Per-Display Updates

    func updateGlobalDisplaySyncEnabled(_ enabled: Bool) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplaySyncEnabled", ["enabled": enabled]); return }

        guard config.isGlobalDisplaySyncEnabled != enabled else { return }

        displayModeTransitionGeneration &+= 1
        let transitionGeneration = displayModeTransitionGeneration
        displayModeTransitionTask?.cancel()
        displayModeTransitionTask = nil

        if enabled {
            var newConfig = config
            newConfig.isGlobalDisplaySyncEnabled = true
            updateConfig(newConfig)
            GlobalWallpaperSyncCoordinator.shared.synchronizeCurrentWallpaperAfterEnabling()
            return
        }

        // 先让旧全局选片任务失效；其底层全局事务会在异步切换阶段完整收尾。
        globalRotationGeneration &+= 1
        let supersededGlobalTask = globalRotationTask
        supersededGlobalTask?.cancel()
        globalRotationTask = nil
        activeGlobalRotationIsManual = false
        pendingManualGlobalRotation = nil
        globalOnEndSwitchCooldownUntil = nil
        failedApplyRetryAfter.removeValue(forKey: globalSchedulerStateKey)

        var newConfig = config
        newConfig.isGlobalDisplaySyncEnabled = false
        updateConfig(newConfig)

        // updateConfig 会按独立配置启动计时器；模式切换完成前先阻止它抢跑。
        cancelDispatchTimer()
        cancelTimedRotation()

        displayModeTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled,
                  self.displayModeTransitionGeneration == transitionGeneration,
                  !self.config.isGlobalDisplaySyncEnabled else { return }

            // 等待已开始的全局事务结束，避免它在各屏重选后又覆盖全部屏幕。
            await GlobalWallpaperSyncCoordinator.shared.drainBeforeLeavingGlobalMode()
            if let supersededGlobalTask {
                await supersededGlobalTask.value
            }

            guard !Task.isCancelled,
                  self.displayModeTransitionGeneration == transitionGeneration,
                  !self.config.isGlobalDisplaySyncEnabled else { return }

            // 先把当前共享 AVPlayer 拆成各屏独立播放器；未启用调度的屏幕保留当前画面。
            if let primary = NSScreen.screensOrderedForDisplay.first,
               VideoWallpaperManager.shared.isVideoWallpaperActive {
                VideoWallpaperManager.shared.setSharedDecoderPlaybackEnabled(
                    false,
                    sourceScreen: primary
                )
            }

            await self.applyIndependentSelectionsAfterGlobalDisable(
                transitionGeneration: transitionGeneration
            )

            guard self.displayModeTransitionGeneration == transitionGeneration,
                  !self.config.isGlobalDisplaySyncEnabled else { return }
            self.displayModeTransitionTask = nil
            if self.isRunning {
                self.scheduleNextChange()
            }
        }
    }

    /// 按每块显示器已保存的启用状态、内容范围、文件夹过滤和顺序立即重选一次。
    private func applyIndependentSelectionsAfterGlobalDisable(
        transitionGeneration: UInt64
    ) async {
        guard isManagedLibraryAvailable(forceRefresh: true) else {
            print("\(logTag) Global sync disabled: managed library root unavailable")
            return
        }

        for screen in NSScreen.screensOrderedForDisplay {
            guard !Task.isCancelled,
                  displayModeTransitionGeneration == transitionGeneration,
                  !config.isGlobalDisplaySyncEnabled else { return }

            let screenID = screen.wallpaperScreenIdentifier
            let displayConfig = resolvedDisplayConfig(for: screen)
            guard displayConfig.isEnabled else {
                print("\(logTag) Global sync disabled: scheduler remains off for \(screen.localizedName)")
                continue
            }

            let items = getSchedulableItems(for: displayConfig)
            guard let item = selectNextItem(
                from: items,
                lastID: lastChangedItemIDs[screenID],
                screenID: screenID,
                order: displayConfig.order
            ) else {
                print("\(logTag) Global sync disabled: no candidate for \(screen.localizedName)")
                continue
            }

            let success = await applyItem(item, toScreenID: screenID)
            guard displayModeTransitionGeneration == transitionGeneration,
                  !config.isGlobalDisplaySyncEnabled else { return }
            if success {
                lastChangeTimes[screenID] = Date()
                noteApplied(itemID: item.id, stateKey: screenID)
                failedApplyRetryAfter.removeValue(forKey: screenID)
                print("\(logTag) Activated independent scheduler for \(screen.localizedName): \(item.title)")
            } else {
                failedApplyRetryAfter[screenID] = Date().addingTimeInterval(failedApplyRetryDelay)
                print("\(logTag) Failed initial independent selection for \(screen.localizedName)")
            }
        }
        persistSchedulerState()
    }

    func updateGlobalDisplayEnabled(_ enabled: Bool) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplayEnabled", ["enabled": enabled]); return }

        let wasUsingOnEndPlayback = config.globalDisplayConfig.isEnabled
            && config.globalDisplayConfig.isOnEndMode
        updateGlobalDisplayConfig { $0.isEnabled = enabled }
        let isUsingOnEndPlayback = config.globalDisplayConfig.isEnabled
            && config.globalDisplayConfig.isOnEndMode
        if wasUsingOnEndPlayback != isUsingOnEndPlayback {
            reconfigureCurrentGlobalVideoForScheduling()
        }
    }

    func updateGlobalDisplayInterval(_ minutes: Int) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplayInterval", ["minutes": minutes]); return }

        let wasOnEndMode = config.globalDisplayConfig.isOnEndMode
        updateGlobalDisplayConfig { $0.intervalMinutes = minutes }
        if wasOnEndMode != config.globalDisplayConfig.isOnEndMode {
            reconfigureCurrentGlobalVideoForScheduling()
        }
    }

    func updateGlobalDisplayOrder(_ order: ScheduleOrder) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplayOrder", ["order": order.rawValue]); return }

        updateGlobalDisplayConfig { $0.order = order }
    }

    func updateGlobalDisplayIncludeWallpapers(_ include: Bool) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplayIncludeWallpapers", ["include": include]); return }

        updateGlobalDisplayConfig { $0.includeWallpapers = include }
    }

    func updateGlobalDisplayIncludeMedia(_ include: Bool) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplayIncludeMedia", ["include": include]); return }

        updateGlobalDisplayConfig { $0.includeMedia = include }
    }

    func updateGlobalDisplayFolderIDs(_ folderIDs: [String]?) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplayFolderIDs", ["folderIDs": folderIDs]); return }

        updateGlobalDisplayConfig { $0.folderIDs = folderIDs }
    }

    func updateGlobalDisplayWebSceneSwitchSeconds(_ seconds: Int?) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateGlobalDisplayWebSceneSwitchSeconds", ["seconds": seconds]); return }

        updateGlobalDisplayConfig { $0.webSceneSwitchSeconds = seconds }
    }

    private func updateGlobalDisplayConfig(_ mutate: (inout DisplaySchedulerConfig) -> Void) {
        var newConfig = config
        mutate(&newConfig.globalDisplayConfig)
        updateConfig(newConfig)
    }

    /// An existing AVPlayerLooper cannot change into non-looping playback by
    /// configuration alone. Rebuild the global player whenever the scheduling
    /// mode crosses the play-to-end boundary.
    private func reconfigureCurrentGlobalVideoForScheduling() {
        guard config.isGlobalDisplaySyncEnabled,
              let videoURL = VideoWallpaperManager.shared.currentVideoURL,
              FileManager.default.fileExists(atPath: videoURL.path) else {
            return
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let posterURL = VideoWallpaperManager.shared.currentPosterURL
        Task { @MainActor in
            do {
                try await VideoWallpaperManager.shared.applyVideoWallpaper(
                    from: videoURL,
                    posterURL: posterURL,
                    muted: VideoWallpaperManager.shared.isMuted,
                    targetScreens: screens,
                    animatedTransition: false,
                    usesSharedVideoDecoder: screens.count > 1,
                    forceRebuild: true
                )
                print("\(logTag) Reconfigured global video playback for scheduler mode")
            } catch {
                print("\(logTag) Failed to reconfigure global video playback: \(error.localizedDescription)")
            }
        }
    }

    /// 进入播完即换：把当前视频重建为非循环并挂播放结束观察者；
    /// 无本机视频时自动选取一个开始播放。
    /// AVPlayerLooper 无法仅改配置变成非循环，与全局路径
    /// reconfigureCurrentGlobalVideoForScheduling 同理，必须 forceRebuild。
    private func enterOnEndPlaybackNow(for screenID: String) {
        guard let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
            print("\(logTag) ⚠️ Could not find screen with ID \(screenID) to apply on-end mode")
            return
        }
        Task { @MainActor in
            // 检查是否是 Web 壁纸（由 WallpaperEngineXBridge 管理）
            let isWebWallpaper = WallpaperEngineXBridge.shared.isManaging(screen: screen)
            let hasVideo = VideoWallpaperManager.shared.hasActiveWallpaper(on: screen)
            print("\(logTag) Screen \(screenID) state: isWeb=\(isWebWallpaper), hasVideo=\(hasVideo)")

            // 已有本机视频壁纸：重新应用以禁用循环（播完即换非循环模式）
            if hasVideo, let videoURL = VideoWallpaperManager.shared.videoURL(for: screen) {
                let posterURL = VideoWallpaperManager.shared.posterURL(for: screen)
                print("\(logTag) Reapplying video wallpaper with forceRebuild to disable looping: \(videoURL.lastPathComponent)")
                try? await VideoWallpaperManager.shared.applyVideoWallpaper(
                    from: videoURL,
                    posterURL: posterURL,
                    muted: VideoWallpaperManager.shared.isMuted,
                    targetScreen: screen,
                    forceRebuild: true
                )
                print("\(logTag) ✅ On-end mode active, reapplied wallpaper for screen \(screenID)")
                return
            }

            // 无本机视频壁纸（静态图片 / Web CLI 壁纸等）：自动选取一个视频开始播放
            if isWebWallpaper {
                print("\(logTag) On-end mode: stopping CLI Web wallpaper to switch to video")
                WallpaperEngineXBridge.shared.ensureStoppedForNonCLIWallpaper(for: screen)
            }
            print("\(logTag) On-end mode: no active video, auto-selecting first video wallpaper for screen \(screenID)")
            self.triggerNextWallpaper(for: screenID)
        }
    }

    /// 写入前把「当前 screenID」规范到真实配置 key。
    /// sleep/wake 后 UI 传来的是新 NSScreenNumber，但配置可能仍在旧 id 下；
    /// 若不迁移就直接写，会留下双份配置并在设置页看起来像 2/3 对调。
    private func canonicalDisplayConfigScreenID(_ screenID: String) -> String? {
        guard let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
            return nil
        }
        if canScheduleForCurrentScreens { reconcileDisplayOwnership() }
        if let existing = existingConfigScreenID(for: screen) { return existing }
        let hardware = WallpaperScreenIdentity.schedulerHardwareKey(screen.schedulerConfigFingerprint)
        // An ambiguous/late identical monitor must not inherit or overwrite a
        // stored folder selection. Wait for its siblings to finish connecting.
        guard config.displayConfigs[screenID] == nil,
              !savedDisplayFingerprints().values.contains(where: {
                  WallpaperScreenIdentity.schedulerHardwareKey($0) == hardware
              }) else {
            AppLogger.error(.wallpaper, "Scheduler rejected display edit: ambiguous owner", metadata: [
                "screenID": screenID,
                "hardware": hardware,
                "hasOwnConfig": config.displayConfigs[screenID] != nil ? "yes" : "no",
                "sameHardwareSaved": savedDisplayFingerprints().filter {
                    WallpaperScreenIdentity.schedulerHardwareKey($0.value) == hardware
                }.keys.sorted().joined(separator: ",")
            ])
            return nil
        }
        // First configuration of a new hardware group records every sibling,
        // including disabled ones. Otherwise configuring just the left twin
        // creates a 1-saved/2-live ambiguity on the very next settings edit.
        let siblings = NSScreen.screens.filter {
            WallpaperScreenIdentity.schedulerHardwareKey($0.schedulerConfigFingerprint) == hardware
        }
        guard !isScreenArrangementSettling,
              siblings.allSatisfy({ config.displayConfigs[$0.wallpaperScreenIdentifier] == nil }) else { return nil }
        for sibling in siblings {
            let key = sibling.wallpaperScreenIdentifier
            var disabled = unresolvedDisplayConfig
            disabled.displayFingerprint = sibling.schedulerConfigFingerprint
            config.displayConfigs[key] = disabled
            displayFingerprints[key] = sibling.schedulerConfigFingerprint
        }
        return screenID
    }

    func updateDisplayEnabled(_ enabled: Bool, for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateDisplayEnabled", ["enabled": enabled, "screenID": screenID]); return }

        guard let screenID = canonicalDisplayConfigScreenID(screenID) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        let wasUsingOnEndPlayback = displayConfig.isEnabled && displayConfig.isOnEndMode
        displayConfig.isEnabled = enabled
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
        let isUsingOnEndPlayback = displayConfig.isEnabled && displayConfig.isOnEndMode

        guard canScheduleForCurrentScreens else { return }

        if !enabled {
            if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                if wasUsingOnEndPlayback, let videoURL = VideoWallpaperManager.shared.videoURL(for: screen) {
                    // "播完即换"模式下关闭自动切换：重新应用当前视频并启用循环播放，
                    // 让视频继续播放而不是直接停掉整个动态壁纸
                    Task { @MainActor in
                        let posterURL = VideoWallpaperManager.shared.posterURL(for: screen)
                        try? await VideoWallpaperManager.shared.applyVideoWallpaper(
                            from: videoURL,
                            posterURL: posterURL,
                            muted: VideoWallpaperManager.shared.isMuted,
                            targetScreen: screen,
                            forceRebuild: true
                        )
                        print("\(logTag) Auto-switch disabled for screen \(screenID) (was on-end mode), re-enabled looping")
                    }
                } else {
                    // 普通定时模式下关闭自动切换：停止定时器即可，不关闭动态壁纸
                    print("\(logTag) Auto-switch disabled for screen \(screenID), video wallpaper kept running")
                }
            }
        } else if !wasUsingOnEndPlayback && isUsingOnEndPlayback {
            // 开启自动切换且已是播完即换：当前视频仍是循环播放（未挂播完观察者），
            // 不重建的话播完即换永远不触发（与全局路径 updateGlobalDisplayEnabled 对齐）。
            enterOnEndPlaybackNow(for: screenID)
        }
    }

    func updateDisplayInterval(_ minutes: Int, for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateDisplayInterval", ["minutes": minutes, "screenID": screenID]); return }

        guard let screenID = canonicalDisplayConfigScreenID(screenID) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        let wasOnEndMode = displayConfig.isOnEndMode
        displayConfig.intervalMinutes = minutes
        let isNowOnEndMode = minutes == SchedulerConfig.intervalOnEndMinutes
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
        guard canScheduleForCurrentScreens else { return }

        // 如果切换到"播完即换"模式，需要重新应用壁纸以启用非循环播放器。
        // 仅在自动切换已开启时立即重建；未开启时由 updateDisplayEnabled 的开启路径
        // 统一处理，避免禁用状态下做一次循环模式不变的无谓重建。
        if !wasOnEndMode && isNowOnEndMode {
            print("\(logTag) Detected switch to on-end mode for screen \(screenID)")
            if displayConfig.isEnabled {
                enterOnEndPlaybackNow(for: screenID)
            }
        } else if wasOnEndMode && !isNowOnEndMode {
            // 如果从"播完即换"模式切换回来，需要重新启用循环播放
            if displayConfig.isEnabled,
               let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) {
                Task { @MainActor in
                    if let videoURL = VideoWallpaperManager.shared.videoURL(for: screen) {
                        let posterURL = VideoWallpaperManager.shared.posterURL(for: screen)
                        try? await VideoWallpaperManager.shared.applyVideoWallpaper(
                            from: videoURL,
                            posterURL: posterURL,
                            muted: VideoWallpaperManager.shared.isMuted,
                            targetScreen: screen,
                            forceRebuild: true
                        )
                        print("\(logTag) Switched from on-end mode, reapplied wallpaper with looping for screen \(screenID)")
                    }
                }
            }
        }
    }

    func updateDisplayOrder(_ order: ScheduleOrder, for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateDisplayOrder", ["order": order.rawValue, "screenID": screenID]); return }

        guard let screenID = canonicalDisplayConfigScreenID(screenID) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        displayConfig.order = order
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
    }

    func updateDisplayIncludeWallpapers(_ include: Bool, for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateDisplayIncludeWallpapers", ["include": include, "screenID": screenID]); return }

        guard let screenID = canonicalDisplayConfigScreenID(screenID) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        displayConfig.includeWallpapers = include
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
    }

    func updateDisplayIncludeMedia(_ include: Bool, for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateDisplayIncludeMedia", ["include": include, "screenID": screenID]); return }

        guard let screenID = canonicalDisplayConfigScreenID(screenID) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        displayConfig.includeMedia = include
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
    }

    func updateDisplayFolderIDs(_ folderIDs: [String]?, for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateDisplayFolderIDs", ["folderIDs": folderIDs, "screenID": screenID]); return }

        guard let screenID = canonicalDisplayConfigScreenID(screenID) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        displayConfig.folderIDs = folderIDs
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
    }

    func updateDisplayWebSceneSwitchSeconds(_ seconds: Int?, for screenID: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.updateDisplayWebSceneSwitchSeconds", ["seconds": seconds, "screenID": screenID]); return }

        guard let screenID = canonicalDisplayConfigScreenID(screenID) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        displayConfig.webSceneSwitchSeconds = seconds
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
    }

    /// 外接显示器变更后，重新把当前全局壁纸覆盖到完整的屏幕集合。
    /// 调度器只发起统一应用；媒体类型分发不在此处实现。
    func synchronizeCurrentGlobalWallpaperToConnectedDisplays() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.synchronizeCurrentGlobalWallpaperToConnectedDisplays", [:]); return }

        guard config.isGlobalDisplaySyncEnabled else { return }
        if VideoWallpaperManager.shared.isVideoWallpaperActive {
            VideoWallpaperManager.shared.refreshSharedDecoderTargets()
        } else {
            GlobalWallpaperSyncCoordinator.shared.reapplyToConnectedDisplays()
        }
    }

    /// Configures a newly connected external display to use the same schedulable
    /// range as the primary display while choosing its first item randomly.
    func configureExternalDisplayForRandomAllWallpapers(_ screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.configureExternalDisplayForRandomAllWallpapers", ["screen": screen]); return }

        guard !config.isGlobalDisplaySyncEnabled else { return }
        guard let screenID = canonicalDisplayConfigScreenID(screen.wallpaperScreenIdentifier) else { return }
        var newConfig = config
        let primary = NSScreen.screens.first
        var displayConfig = primary.map { resolvedDisplayConfig(for: $0) }
            ?? newConfig.storedDisplayConfig(for: screenID)
        displayConfig.isEnabled = true
        displayConfig.order = .random
        displayConfig.folderIDs = nil
        displayConfig.displayFingerprint = screen.schedulerConfigFingerprint
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
        triggerRandomWallpaperNow(for: screenID)
    }

    /// Keeps the display outside automatic rotation until the user explicitly
    /// chooses a wallpaper or enables its scheduler settings.
    func configureExternalDisplayWithoutAutoSwitch(_ screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.configureExternalDisplayWithoutAutoSwitch", ["screen": screen]); return }

        guard !config.isGlobalDisplaySyncEnabled else { return }
        guard let screenID = canonicalDisplayConfigScreenID(screen.wallpaperScreenIdentifier) else { return }
        var newConfig = config
        var displayConfig = newConfig.storedDisplayConfig(for: screenID)
        displayConfig.isEnabled = false
        newConfig.displayConfigs[screenID] = displayConfig
        updateConfig(newConfig)
    }

    /// Removes scheduler-only state for a disconnected display that the user did
    /// not choose to retain. Rendering services own cleanup of their own states.
    func discardPersistedDisplayState(screenID: String, fingerprint: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("scheduler.discardPersistedDisplayState", ["screenID": screenID, "fingerprint": fingerprint]); return }

        var newConfig = config
        let matchingIDs = Set(newConfig.displayConfigs.keys.filter {
            let stored = newConfig.displayConfigs[$0]?.displayFingerprint ?? displayFingerprints[$0]
            return stored == fingerprint || (stored == nil && $0 == screenID)
        })
        for id in matchingIDs {
            newConfig.displayConfigs.removeValue(forKey: id)
            displayFingerprints.removeValue(forKey: id)
            lastChangedItemIDs.removeValue(forKey: id)
            lastChangeTimes.removeValue(forKey: id)
            usedItemIDs.removeValue(forKey: id)
        }
        updateConfig(newConfig)
        persistSchedulerState()
        saveDisplayFingerprints()
    }

    // MARK: - Scheduling

    /// User-facing rotation interval for a timed (non-event) display config.
    /// Returns nil when the display only switches on unlock / pure on-end video events.
    private func timedIntervalSeconds(for displayConfig: DisplaySchedulerConfig) -> TimeInterval? {
        guard displayConfig.isEnabled, !displayConfig.isOnUnlockMode else { return nil }
        if displayConfig.isOnEndMode {
            return displayConfig.webSceneSwitchSeconds.map(TimeInterval.init)
        }
        guard displayConfig.intervalMinutes > 0 else { return nil }
        return TimeInterval(displayConfig.intervalMinutes * 60)
    }

    /// 记录「该屏不参与定时轮换」的原因，仅在签名变化时打一条，避免刷屏。
    /// `timedIntervalSeconds` 返回 nil 有四种成因，只有"播完即换 + 无秒级兜底"
    /// 这一种会让该屏完全依赖播完事件 —— 一旦那条链断掉，画面永久静止且日志里
    /// 没有任何痕迹（2026-10-25 用户日志：主屏 40 分钟零调度事件）。
    private func logOnEndIdleIfNeeded(
        screen: NSScreen,
        screenID: String,
        config: DisplaySchedulerConfig
    ) {
        guard config.isEnabled, !config.isOnUnlockMode, config.isOnEndMode else {
            // 未启用 / 解锁即换 / 普通定时：都是常规态，清掉签名即可。
            onEndIdleLogSignatures.removeValue(forKey: screenID)
            return
        }
        let video = VideoWallpaperManager.shared
        let hasVideo = video.hasActiveWallpaper(on: screen)
        let playing = video.playingScreenIDs.contains(screenID)
        // isPaused 在没有 player 时返回 true，直接用会把「该屏没有视频」误标成
        // 「已暂停」，两个完全不同的排障方向。先判有无，再判是否暂停。
        let paused = hasVideo && video.isPaused(on: screen)
        let videoState: String
        switch (hasVideo, playing, paused) {
        case (false, _, _): videoState = "none(无本机视频)"
        case (_, true, _): videoState = "playing"
        case (_, _, true): videoState = "paused(暂停或播完冻结)"
        default: videoState = "stopped-but-window-lives(窗在但不在输出帧)"
        }
        let signature = "onEnd=1,seconds=nil,video=\(videoState)"
        guard onEndIdleLogSignatures[screenID] != signature else { return }
        onEndIdleLogSignatures[screenID] = signature
        AppLogger.warn(.wallpaper, "该屏处于「播完即换」但未设秒级兜底，不参与定时轮换", metadata: [
            "screenID": screenID,
            "screen": screen.localizedName,
            "isOnEndMode": "true",
            "webSceneSwitchSeconds": "nil(仅等播完事件)",
            "videoState": videoState,
            "hint": "若 videoState 为 paused/stopped 且画面静止，说明播完通知链没把它推进下一张"
        ])
    }

    /// Earliest wall-clock time this state key is eligible for a timed switch.
    private func dueDate(
        forStateKey stateKey: String,
        interval: TimeInterval,
        now: Date
    ) -> Date {
        let base: Date
        if let last = lastChangeTimes[stateKey] {
            base = last.addingTimeInterval(interval - intervalEligibilitySlack)
        } else {
            // No prior change: allow immediately (first enable / fresh screen).
            base = now
        }
        if let retryAfter = failedApplyRetryAfter[stateKey], retryAfter > base {
            return retryAfter
        }
        return base
    }

    /// UI must not resolve a security-scoped root just to enable a menu item.
    /// Unknown health permits a metadata candidate, never a successful apply.
    private func isCachedManagedLibraryAvailableForUI() -> Bool {
        guard let cached = managedLibraryRootAvailability else { return true }
        if !cached.isAvailable, (unavailableLibraryRetryUntil ?? .distantPast) <= Date() {
            // Menus can be queried while stopped or in pure on-end mode (no timer).
            // Expired negatives must still get a chance to notice a recovered volume.
            refreshManagedLibraryAvailabilityInBackground(rootPath: cached.path)
        }
        return cached.isAvailable
    }

    /// The scheduler's source of truth is the managed download library. Checking
    /// its root once per actual switch is much cheaper than stat'ing every item
    /// on a removable volume.
    ///
    /// stat 可能在休眠的外置卷上阻塞数秒（用户库常在 /Volumes/* 外置盒），
    /// 必须留在主线程外：forceRefresh 只表示「希望新鲜值」，改为返回缓存值并
    /// 派后台刷新供下一轮定时器使用。仅首次无缓存时同步查一次（启动期卷通常
    /// 刚被访问过）。修复前每轮定时器在主线程裸 stat，卷休眠时表现为恒定 ~3s
    /// 的主线程卡顿，且以 5s/15s 重试间隔反复出现。
    private func isManagedLibraryAvailable(forceRefresh: Bool = false) -> Bool {
        let rootURL = DownloadPathManager.shared.rootFolderURL.standardizedFileURL
        let rootPath = rootURL.path
        let now = Date()
        if let cached = managedLibraryRootAvailability, cached.path != rootPath {
            managedLibraryRootAvailability = nil
            unavailableLibraryRetryUntil = nil
            lastRootAvailabilityRefreshAt = nil
        }

        let cacheUsable: Bool
        if let cached = managedLibraryRootAvailability, cached.path == rootPath {
            cacheUsable = cached.isAvailable || (unavailableLibraryRetryUntil ?? .distantPast) > now
        } else {
            cacheUsable = false
        }

        if let cached = managedLibraryRootAvailability, cached.path == rootPath, cacheUsable || !forceRefresh {
            if forceRefresh {
                refreshManagedLibraryAvailabilityInBackground(rootPath: rootPath)
            }
            return cached.isAvailable
        }

        if managedLibraryRootAvailability == nil {
            // 首查：无缓存可用，同步建立基线。
            let isAvailable = FileManager.default.fileExists(atPath: rootPath)
            managedLibraryRootAvailability = (path: rootPath, isAvailable: isAvailable)
            unavailableLibraryRetryUntil = isAvailable
                ? nil
                : Date().addingTimeInterval(unavailableLibraryRetryDelay)
            return isAvailable
        }

        // 有缓存但已过期/被标记不可用：派后台刷新，本轮以缓存值作答。
        refreshManagedLibraryAvailabilityInBackground(rootPath: rootPath)
        return managedLibraryRootAvailability?.isAvailable ?? false
    }

    /// 后台刷新库根目录可用性缓存（2s 节流，防止 5s 轮询期间重复 stat 休眠卷）。
    private func refreshManagedLibraryAvailabilityInBackground(rootPath: String) {
        let now = Date()
        if let last = lastRootAvailabilityRefreshAt,
           now.timeIntervalSince(last) < 2 {
            return
        }
        lastRootAvailabilityRefreshAt = now
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let isAvailable = FileManager.default.fileExists(atPath: rootPath)
            DispatchQueue.main.async {
                guard let self,
                      self.managedLibraryRootAvailability?.path == rootPath else { return }
                self.managedLibraryRootAvailability = (path: rootPath, isAvailable: isAvailable)
                self.unavailableLibraryRetryUntil = isAvailable
                    ? nil
                    : Date().addingTimeInterval(self.unavailableLibraryRetryDelay)
                self.objectWillChange.send()
            }
        }
    }

    /// Next one-shot fire: earliest due time among timed displays, or a short
    /// deferred poll when apply is blocked. nil = event-driven only (no timer).
    private func nextTimerFireDate(from now: Date) -> Date? {
        if let retryUntil = unavailableLibraryRetryUntil, retryUntil > now {
            return retryUntil
        }

        if WallpaperEngineXBridge.shared.isSettingWallpaper
            || timedRotationTask != nil
            || globalRotationTask != nil {
            return now.addingTimeInterval(deferredRetryDelay)
        }

        var earliest: Date?

        func consider(_ date: Date) {
            if earliest == nil || date < earliest! {
                earliest = date
            }
        }

        if config.isGlobalDisplaySyncEnabled {
            let global = config.globalDisplayConfig
            guard let interval = timedIntervalSeconds(for: global) else { return nil }
            if global.isOnEndMode, VideoWallpaperManager.shared.isVideoWallpaperActive {
                // Pure video on-end: web/scene timer only applies when no native video.
                // Keep a light poll so we notice when video stops.
                consider(now.addingTimeInterval(deferredRetryDelay))
                return earliest
            }
            consider(dueDate(forStateKey: globalSchedulerStateKey, interval: interval, now: now))
            return earliest
        }

        var hasTimedDisplay = false
        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            let displayConfig = resolvedDisplayConfig(for: screen)
            guard let interval = timedIntervalSeconds(for: displayConfig) else {
                // 这里才是本案的真实盲区：一旦所有屏都走这条 continue，
                // hasTimedDisplay 保持 false → nextTimerFireDate 返回 nil →
                // 定时器根本不会被 arm，于是 `changeWallpaperIfNeeded` 永远不跑、
                // 连 tick 都没有，任何依赖 tick 的诊断都不会出现。所以打点必须
                // 落在本处（触发时机是 refresh/reconfigure，不是每 tick，噪声可控）。
                logOnEndIdleIfNeeded(screen: screen, screenID: screenID, config: displayConfig)
                continue
            }
            hasTimedDisplay = true
            if onEndSwitchInFlightScreens.contains(screenID) || onEndSwitchTasks[screenID] != nil {
                consider(now.addingTimeInterval(deferredRetryDelay))
                continue
            }
            if displayConfig.isOnEndMode,
               VideoWallpaperManager.shared.hasActiveWallpaper(on: screen) {
                consider(now.addingTimeInterval(deferredRetryDelay))
                continue
            }
            consider(dueDate(forStateKey: screenID, interval: interval, now: now))
        }
        return hasTimedDisplay ? earliest : nil
    }

    private func cancelDispatchTimer() {
        dispatchTimer?.cancel()
        dispatchTimer = nil
    }

    /// Arm a one-shot timer for the next due switch (not a fixed repeating period).
    /// - Parameter earliestDelay: Optional floor on delay (e.g. empty-library poll backoff).
    private func scheduleNextChange(earliestDelay: TimeInterval = 0) {
        cancelDispatchTimer()
        guard isRunning, !isScreenLocked, canScheduleForCurrentScreens,
              !isBatteryRotationSuspended else { return }

        let now = Date()
        guard let nextFire = nextTimerFireDate(from: now) else {
            print("\(logTag) All enabled displays use event-driven modes, no timer needed")
            return
        }

        let delay = max(nextFire.timeIntervalSince(now), minimumTimerDelay, earliestDelay)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // One-shot: recompute after each fire so interval tracks last successful apply.
        timer.schedule(deadline: .now() + delay, repeating: .never, leeway: scheduleLeeway)
        timer.setEventHandler { [weak self] in
            self?.handleTimerFired()
        }
        timer.activate()
        dispatchTimer = timer
        print("\(logTag) Next check in \(String(format: "%.1f", delay))s")
    }

    private func handleTimerFired() {
        dispatchTimer = nil
        let startedWork = changeWallpaperIfNeeded()
        // If a batch started, it reschedules when finished; otherwise re-arm now.
        if isRunning, !startedWork, timedRotationTask == nil, globalRotationTask == nil {
            // Due but nothing applied (empty library / blocked path): avoid a 0.25s spin.
            if let next = nextTimerFireDate(from: Date()), next.timeIntervalSinceNow <= minimumTimerDelay {
                scheduleNextChange(earliestDelay: deferredRetryDelay)
            } else {
                scheduleNextChange()
            }
        }
    }

    /// - Returns: true if a timed apply batch was started (caller must not re-arm;
    ///   the batch re-arms on completion).
    @discardableResult
    private func changeWallpaperIfNeeded() -> Bool {
        guard canScheduleForCurrentScreens, !isBatteryRotationSuspended else { return false }
        // 轮换跟随自动暂停：壁纸被自动暂停期间到点不换（换片会重新激活渲染）。
        // 挂起期间定时器轻轮询，暂停解除的 tick 会从这里恢复正常轮换。
        let autoPauseSuppressed = isRotationSuspendedByAutoPause()
        if autoPauseSuppressed != rotationSuppressedByAutoPause {
            print("\(logTag) Auto-pause tracking now \(autoPauseSuppressed ? "suppressing" : "released for") rotation")
            rotationSuppressedByAutoPause = autoPauseSuppressed
        }
        if isScreenLocked {
            clearStuckScreenLockIfNeeded(source: "timer")
        }
        guard !isScreenLocked else { return false }
        guard !manualWallpaperApplyInFlight else {
            print("\(logTag) Skipping: manual wallpaper setting in progress")
            return false
        }
        guard !WallpaperEngineXBridge.shared.isSettingWallpaper else {
            print("\(logTag) Skipping: manual wallpaper setting in progress")
            return false
        }
        if config.isGlobalDisplaySyncEnabled {
            return changeGlobalWallpaperIfNeeded()
        }
        guard isManagedLibraryAvailable(forceRefresh: true) else {
            print("\(logTag) Skipping timed rotation: managed library root unavailable")
            return false
        }
        let screens = NSScreen.screens
        let now = Date()

        // 收集所有需要切换的屏幕及其选中项，然后在一个 Task 内依次执行，
        // 避免多屏同时切换时各自 Task 的 @MainActor 片段互相打断导致状态不一致。
        typealias PendingChange = (screenID: String, item: SchedulableItem, screen: NSScreen)
        var pending: [PendingChange] = []

        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            let displayConfig = resolvedDisplayConfig(for: screen)
            guard displayConfig.isEnabled else { continue }
            guard !displayConfig.isOnUnlockMode else { continue }

            // 用户手动关闭该屏壁纸期间不自动拉起；重新开启（有活跃壁纸）时自然解除抑制。
            guard !isSuppressedForScheduling(screen: screen, stateKey: screenID) else {
                print("\(logTag) Skipping screen \(screenID): suppressed by manual stop")
                continue
            }
            // 轮换跟随自动暂停：该屏壁纸正被自动暂停（全屏覆盖/前台/窗口覆盖/
            // 非活动屏）时不换，换片会重新激活被暂停的渲染。lastChangeTimes
            // 不动，暂停解除后按原时刻照常轮换。
            if autoPauseSuppressed, autoPausedScreenIDsForRotation.contains(screenID) {
                continue
            }
            guard let interval = timedIntervalSeconds(for: displayConfig) else {
                logOnEndIdleIfNeeded(screen: screen, screenID: screenID, config: displayConfig)
                continue
            }

            // 同一屏已有播完即换任务在途时，定时轮换跳过该屏，避免并发抢占导致
            // WallpaperApplySupersededError 与连续重复重试。
            if onEndSwitchInFlightScreens.contains(screenID) || onEndSwitchTasks[screenID] != nil {
                continue
            }

            // "播完即换"模式设置了秒级兜底时，Web/Scene/静态图都由定时器继续轮换。
            // 本机视频仍必须等播放完成通知，不能被秒级定时器中途切走。
            if displayConfig.isOnEndMode {
                guard !VideoWallpaperManager.shared.hasActiveWallpaper(on: screen) else {
                    continue
                }
            }

            if dueDate(forStateKey: screenID, interval: interval, now: now) > now {
                continue
            }

            let items = getSchedulableItems(for: displayConfig)
            if items.isEmpty {
                let context = displayConfig.isOnEndMode
                    ? "on-end mode with webSceneSwitchSeconds"
                    : "wallpapers=\(displayConfig.includeWallpapers), media=\(displayConfig.includeMedia)"
                print("\(logTag) Screen \(screenID): no schedulable items (\(context))")
                continue
            }

            guard let item = selectNextItem(
                from: items,
                lastID: lastChangedItemIDs[screenID],
                screenID: screenID,
                order: displayConfig.order
            ) else {
                print("\(logTag) Screen \(screenID): item selection returned nil")
                continue
            }

            pending.append((screenID, item, screen))
        }

        guard !pending.isEmpty else { return false }
        guard timedRotationTask == nil else {
            print("\(logTag) Timed rotation already in flight; coalescing tick")
            return true
        }

        let generation = timedRotationGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.timedRotationGeneration == generation {
                    self.timedRotationTask = nil
                    if self.isRunning {
                        self.scheduleNextChange()
                    }
                }
            }

            for (index, change) in pending.enumerated() {
                guard self.timedRotationGeneration == generation,
                      await self.waitBeforeApplyingBatchedWallpaper(index: index) else {
                    return
                }
                let (screenID, item, _) = change
                let bakeStatus = item.bakedVideoPath != nil ? "mp4" : "none"
                print("\(logTag) Applying '\(item.title)' to screen \(screenID) [bake=\(bakeStatus)]")

                let success = await applyItem(item, toScreenID: screenID)
                guard self.timedRotationGeneration == generation else { return }
                if success {
                    self.failedApplyRetryAfter.removeValue(forKey: screenID)
                    self.lastChangeTimes[screenID] = Date()
                    self.noteApplied(itemID: item.id, stateKey: screenID)
                    self.persistSchedulerState()
                    print("\(logTag) Successfully applied '\(item.title)' to screen \(screenID)")
                } else {
                    self.failedApplyRetryAfter[screenID] = Date().addingTimeInterval(self.failedApplyRetryDelay)
                    print("\(logTag) Failed to apply '\(item.title)' to screen \(screenID), retry in \(Int(self.failedApplyRetryDelay))s")
                }
            }
        }
        timedRotationTask = task
        return true
    }

    private func changeUnlockWallpapersIfNeeded() {
        guard canScheduleForCurrentScreens else { pendingUnlockSwitch = true; return }
        guard !isScreenLocked else { return }
        guard !manualWallpaperApplyInFlight else {
            print("\(logTag) Skipping unlock switch: manual wallpaper setting in progress")
            return
        }
        guard !WallpaperEngineXBridge.shared.isSettingWallpaper else {
            print("\(logTag) Skipping unlock switch: manual wallpaper setting in progress")
            return
        }
        if config.isGlobalDisplaySyncEnabled {
            let global = config.globalDisplayConfig
            guard global.isEnabled, global.isOnUnlockMode else { return }
            applyNextGlobalWallpaper(requiredMode: nil)
            return
        }
        guard isManagedLibraryAvailable(forceRefresh: true) else {
            print("\(logTag) Skipping unlock switch: managed library root unavailable")
            return
        }

        let now = Date()
        if let lastUnlockSwitchTime,
           now.timeIntervalSince(lastUnlockSwitchTime) < 2.0 {
            print("\(logTag) Skipping duplicate unlock switch")
            return
        }

        typealias PendingChange = (screenID: String, item: SchedulableItem)
        var pending: [PendingChange] = []

        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            let displayConfig = resolvedDisplayConfig(for: screen)
            guard displayConfig.isEnabled && displayConfig.isOnUnlockMode else { continue }

            let items = getSchedulableItems(for: displayConfig)
            if items.isEmpty {
                print("\(logTag) Screen \(screenID): no schedulable items for unlock mode")
                continue
            }

            guard let item = selectNextItem(from: items, lastID: lastChangedItemIDs[screenID], screenID: screenID, order: displayConfig.order) else {
                print("\(logTag) Screen \(screenID): item selection returned nil for unlock mode")
                continue
            }

            pending.append((screenID, item))
        }

        guard !pending.isEmpty else { return }
        lastUnlockSwitchTime = now

        let generation = screenChangeGeneration
        unlockRotationTask = Task { @MainActor in
            defer {
                if self.screenChangeGeneration == generation { self.unlockRotationTask = nil }
            }
            for (index, change) in pending.enumerated() {
                guard self.screenChangeGeneration == generation,
                      await self.waitBeforeApplyingBatchedWallpaper(index: index) else {
                    return
                }
                let (screenID, item) = change
                print("\(logTag) Unlock applying '\(item.title)' to screen \(screenID)")

                let success = await applyItem(item, toScreenID: screenID)
                guard !Task.isCancelled, self.screenChangeGeneration == generation else { return }
                if success {
                    self.lastChangeTimes[screenID] = now
                    self.noteApplied(itemID: item.id, stateKey: screenID)
                    self.persistSchedulerState()
                    print("\(logTag) Unlock successfully applied '\(item.title)' to screen \(screenID)")
                } else {
                    print("\(logTag) Unlock failed to apply '\(item.title)' to screen \(screenID)")
                }
            }
        }
    }

    // MARK: - Item Application

    private func waitBeforeApplyingBatchedWallpaper(index: Int) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard index > 0 else { return true }
        let delayNanoseconds = UInt64(index) * 1_200_000_000
        do {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        } catch {
            return false
        }
        return !Task.isCancelled
    }

    private func cancelTimedRotation() {
        timedRotationGeneration &+= 1
        timedRotationTask?.cancel()
        timedRotationTask = nil
    }

    /// 调度只选片 + 触发；真正设壁纸与详情页共用 `LocalWallpaperApplyService`。
    /// - Parameter preferImmediatePresentation: 状态栏/手动下一张为 true，跳过黑场预热并强制桌面合帧。
    private func applyItem(
        _ item: SchedulableItem,
        toScreenID screenID: String,
        preferImmediatePresentation: Bool = false
    ) async -> Bool {
        guard !isPreparingForProcessTermination, !Task.isCancelled,
              canScheduleForCurrentScreens else { return false }
        guard let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
            return false
        }
        guard !hasUnresolvedSavedOwner(for: screen) else { return false }

        let displayConfig = resolvedDisplayConfig(for: screen)
        // 播完即换且未开 web/scene 定时：只能切可接播放完成通知的视频类
        let requirePlaybackEndSupport = displayConfig.isOnEndMode
            && displayConfig.webSceneSwitchSeconds == nil

        // 自动切换常在 App 未激活时发生；短暂拉起 userInitiated activity，
        // 避免 App Nap 挂起桌面层 CA / AVPlayer 首帧提交（表现为要点一下才更新）。
        let applyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Wallpaper auto-switch apply"
        )
        defer { ProcessInfo.processInfo.endActivity(applyActivity) }

        do {
            print("\(logTag) applyItem via LocalWallpaperApplyService '\(item.title)' → \(screen.localizedName) immediate=\(preferImmediatePresentation)")
            // 手动「下一张」也保留首帧预热和交叉淡入，避免先露黑再切换。
            let ok = try await LocalWallpaperApplyService.apply(
                localURL: item.fileURL,
                targetScreens: [screen],
                options: LocalWallpaperApplyService.Options(
                    animatedTransition: true,
                    requirePlaybackEndSupport: requirePlaybackEndSupport,
                    muted: true,
                    // 无预生成 HD poster 时后台抽帧补系统静帧（不阻塞切换）
                    generatePosterFromVideoIfNeeded: true,
                    sceneBakeItemID: item.sceneBakeItemID,
                    bakedVideoPath: item.bakedVideoPath,
                    reason: preferImmediatePresentation ? "scheduler-manual-next" : "scheduler"
                )
            )
            if !ok {
                AppLogger.error(.wallpaper, "onEnd apply 返回 false（类型不支持或条件不满足，将走重试）", metadata: [
                    "item": item.fileURL.lastPathComponent
                ])
            }
            return ok
        } catch LocalWallpaperApplyService.ApplyError.missingFile {
            unavailableSchedulableItemRetryAfter[item.id] = Date().addingTimeInterval(unavailableLibraryRetryDelay)
            AppLogger.error(.wallpaper, "onEnd 项文件缺失，移出本轮换池", metadata: ["item": item.fileURL.lastPathComponent])
            return false
        } catch let error as VideoRepairService.RepairError {
            unavailableSchedulableItemRetryAfter[item.id] = Date().addingTimeInterval(unavailableLibraryRetryDelay)
            AppLogger.error(.wallpaper, "自动切换视频不可解码，移出本轮换池", metadata: [
                "item": item.fileURL.lastPathComponent,
                "error": error.localizedDescription
            ])
            return false
        } catch {
            AppLogger.error(.wallpaper, "onEnd applyItem 失败（将走重试）", metadata: [
                "item": item.fileURL.lastPathComponent,
                "error": String(describing: error)
            ])
            return false
        }
    }

    /// - Returns: true if a global apply task was started or is already in flight.
    @discardableResult
    private func changeGlobalWallpaperIfNeeded() -> Bool {
        // 轮换跟随自动暂停：任一屏被自动暂停压住时整组不换（全局同步共用一个
        // 逻辑 state key，换片会同时重新激活所有屏的渲染）。
        if isRotationSuspendedByAutoPause() {
            print("\(logTag) Skipping global rotation: dynamic wallpaper auto-paused")
            return false
        }
        let global = config.globalDisplayConfig
        guard global.isEnabled, !global.isOnUnlockMode else { return false }
        guard let interval = timedIntervalSeconds(for: global) else { return false }
        let now = Date()

        // 用户手动全局关闭期间不自动拉起；任一屏重新出现活跃动态壁纸时自然解除。
        if userSuppressedScreenIDs.contains(globalSchedulerStateKey) {
            let anyLive = NSScreen.screens.contains { screen in
                !isSuppressedForScheduling(screen: screen, stateKey: globalSchedulerStateKey)
            }
            if !anyLive {
                print("\(logTag) Skipping global rotation: suppressed by manual stop")
                return false
            }
        }

        if global.isOnEndMode {
            // Web/Scene 秒级兜底：仅在没有本机视频时由定时器推进。
            guard !VideoWallpaperManager.shared.isVideoWallpaperActive else { return false }
        }

        if dueDate(forStateKey: globalSchedulerStateKey, interval: interval, now: now) > now {
            return false
        }

        if globalRotationTask != nil {
            print("\(logTag) Global rotation already in flight; coalescing tick")
            return true
        }

        applyNextGlobalWallpaper(requiredMode: global.isOnEndMode ? .onEnd : nil)
        return globalRotationTask != nil
    }

    private func applyItemGlobally(
        _ item: SchedulableItem,
        to screens: [NSScreen],
        preferImmediatePresentation: Bool = false
    ) async -> Bool {
        guard !isPreparingForProcessTermination, !Task.isCancelled,
              canScheduleForCurrentScreens else { return false }
        let displayConfig = config.globalDisplayConfig
        let requirePlaybackEndSupport = displayConfig.isOnEndMode
            && displayConfig.webSceneSwitchSeconds == nil

        let applyActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Wallpaper global auto-switch apply"
        )
        defer { ProcessInfo.processInfo.endActivity(applyActivity) }

        do {
            let ok = try await LocalWallpaperApplyService.apply(
                localURL: item.fileURL,
                targetScreens: screens,
                options: LocalWallpaperApplyService.Options(
                    animatedTransition: true,
                    requirePlaybackEndSupport: requirePlaybackEndSupport,
                    muted: true,
                    // 无预生成 HD poster 时后台抽帧补系统静帧（不阻塞切换）
                    generatePosterFromVideoIfNeeded: true,
                    sceneBakeItemID: item.sceneBakeItemID,
                    bakedVideoPath: item.bakedVideoPath,
                    usesSharedVideoDecoder: screens.count > 1,
                    reason: preferImmediatePresentation ? "globalScheduler-manual-next" : "globalScheduler"
                )
            )
            return ok
        } catch LocalWallpaperApplyService.ApplyError.missingFile {
            unavailableSchedulableItemRetryAfter[item.id] = Date().addingTimeInterval(unavailableLibraryRetryDelay)
            print("\(logTag) Removed missing global item '\(item.title)' from this session's rotation pool")
            return false
        } catch let error as VideoRepairService.RepairError {
            unavailableSchedulableItemRetryAfter[item.id] = Date().addingTimeInterval(unavailableLibraryRetryDelay)
            AppLogger.error(.wallpaper, "全局自动切换视频不可解码，移出本轮换池", metadata: [
                "item": item.fileURL.lastPathComponent,
                "error": error.localizedDescription
            ])
            return false
        } catch {
            print("\(logTag) Global apply failed for '\(item.title)': \(error.localizedDescription)")
            return false
        }
    }

    private let schedulableMediaExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "avi", "flv"]
    private let videoExtensions: Set<String> = ["mp4", "mov", "webm", "mkv", "avi", "m4v", "flv"]
    private let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "bmp", "gif", "webp", "tga", "tif", "tiff"]

    /// 枚举目录中的图片文件，按文件名排序
    private func enumerateImages(in directory: URL) -> [URL] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        return contents
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 根据 preset 配置生成 HTML 图片轮播页面，写入 outputDir/index.html
    private func generatePresetHTML(images: [URL], imagesDir: URL, switchTime: Int, transitionMode: Int, outputDir: URL) {
        // 图片路径相对于 outputDir
        let imagePaths = images.map { url -> String in
            let absPath = url.path
            let dirPath = outputDir.path.hasSuffix("/") ? outputDir.path : outputDir.path + "/"
            if absPath.hasPrefix(dirPath) {
                return String(absPath.dropFirst(dirPath.count))
            }
            return url.lastPathComponent
        }

        let escapedPaths = imagePaths.map { path -> String in
            let escaped = path.replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        let imagesJS = "[\(escapedPaths.joined(separator: ","))]"

        // 过渡动画 CSS
        let transitionCSS: String
        switch transitionMode {
        case 1: // 淡入淡出
            transitionCSS = """
            .slide { opacity: 0; transition: opacity 1.2s ease-in-out; }
            .slide.active { opacity: 1; }
            """
        case 2: // 左右滑动
            transitionCSS = """
            .slide { position: absolute; top: 0; left: 100%; transition: left 1.2s ease-in-out; width: 100%; height: 100%; }
            .slide.active { left: 0; }
            .slide.prev { left: -100%; }
            """
        default: // 淡入淡出（默认）
            transitionCSS = """
            .slide { opacity: 0; transition: opacity 1.2s ease-in-out; }
            .slide.active { opacity: 1; }
            """
        }

        let html = """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <style>
        * { margin: 0; padding: 0; box-sizing: border-box; }
        html, body { width: 100%; height: 100%; overflow: hidden; background: #000; }
        .slideshow { position: relative; width: 100%; height: 100%; }
        .slide {
            position: absolute; top: 0; left: 0; width: 100%; height: 100%;
            background-size: cover; background-position: center; background-repeat: no-repeat;
        }
        \(transitionCSS)
        </style>
        </head>
        <body>
        <div class="slideshow" id="slideshow"></div>
        <script>
        const images = \(imagesJS);
        const switchTime = \(max(switchTime, 1)) * 1000;
        const container = document.getElementById('slideshow');
        let current = 0;

        // 创建所有 slide 元素
        images.forEach((src, i) => {
            const div = document.createElement('div');
            div.className = 'slide' + (i === 0 ? ' active' : '');
            div.style.backgroundImage = 'url("' + src + '")';
            container.appendChild(div);
        });

        const slides = container.querySelectorAll('.slide');

        function nextSlide() {
            slides[current].classList.remove('active');
            if (slides[current].classList) slides[current].classList.add('prev');
            current = (current + 1) % slides.length;
            slides[current].classList.remove('prev');
            slides[current].classList.add('active');
            // 清理 prev 类
            setTimeout(() => {
                slides.forEach((s, i) => { if (i !== current) s.classList.remove('prev'); });
            }, 1300);
        }

        setInterval(nextSlide, switchTime);
        </script>
        </body>
        </html>
        """

        let htmlURL = outputDir.appendingPathComponent("index.html")
        try? html.write(to: htmlURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Item Selection

    /// Lightweight representation of a local item that can be scheduled.
    private struct SchedulableItem: Identifiable {
        let id: String
        let fileURL: URL
        let title: String
        /// 已烘焙的 scene MP4 路径（优先于原始 WE Scene 目录）
        let bakedVideoPath: String?
        /// 生成稳定烘焙抽帧时使用的媒体 item id。
        let sceneBakeItemID: String?
    }

    private func selectNextItem(from items: [SchedulableItem], lastID: String?, screenID: String, order: ScheduleOrder) -> SchedulableItem? {
        guard !items.isEmpty else { return nil }

        switch order {
        case .sequential:
            return selectSequential(from: items, lastID: lastID)
        case .random:
            return selectRandom(from: items, lastID: lastID, screenID: screenID)
        }
    }

    /// 播完即换「下一张」的粘性预约（stateKey → item）。
    /// 预热（peek）时提前定好下一张并缓存；实际切换时优先消费预约，
    /// 保证预热管线必然命中（否则随机顺序下预演与实际是两次独立随机
    /// 抽取，命中率仅 1/(N-1)，预热形同虚设）。
    private var reservedNextOnEndItems: [String: SchedulableItem] = [:]

    /// 预演「播完即换」的下一张：先按真实切换路径选择下一项，再决定
    /// 是否可以预热。预热不能改变候选顺序，也不能绕过随机轮次去重；
    /// 只有直接视频文件才交给独立 renderer 预热。

    func peekNextOnEndPlaybackURL(for screenID: String) -> URL? {
        guard let screen = NSScreen.screens.first(where: {
            $0.wallpaperScreenIdentifier == screenID
        }) else { return nil }
        let displayConfig = resolvedDisplayConfig(for: screen)
        guard displayConfig.isEnabled, displayConfig.isOnEndMode else { return nil }
        guard isManagedLibraryAvailable() else { return nil }
        let items = getSchedulableItems(for: displayConfig)
        guard !items.isEmpty else { return nil }

        let stateKey = config.isGlobalDisplaySyncEnabled
            ? globalSchedulerStateKey
            : screenID
        let lastID = lastChangedItemIDs[stateKey]

        // 预热只接受直接视频文件。Workshop 目录可能最终走烘焙 MP4、
        // wallpaper-wgpu 或其它 apply 路径，不能把目录路径直接交给 AVPlayer。
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]

        let candidate: SchedulableItem?
        switch displayConfig.order {
        case .sequential:
            // 顺序模式必须先在完整候选池中选下一项。若下一项是
            // Workshop/烘焙项，就放弃预热，不能从 direct-video 子集里
            // 偷换成另一项，否则实际顺序会被预约逻辑改写。
            candidate = selectSequential(from: items, lastID: lastID)
        case .random:
            // 与 selectRandom 同口径但不写 usedItemIDs / 不持久化，
            // 避免预演污染实际轮换的随机去重池。
            candidate = chooseRandomCandidate(
                from: items,
                lastID: lastID,
                used: usedItemIDs[stateKey] ?? Set()
            )?.item
        }
        guard let item = candidate else {
            reservedNextOnEndItems.removeValue(forKey: stateKey)
            return nil
        }
        guard item.bakedVideoPath == nil,
              videoExts.contains(item.fileURL.pathExtension.lowercased()) else {
            reservedNextOnEndItems.removeValue(forKey: stateKey)
            return nil
        }
        reservedNextOnEndItems[stateKey] = item
        AppLogger.debug(.wallpaper, "onEnd 预热预约", metadata: [
            "stateKey": stateKey,
            "item": item.fileURL.lastPathComponent
        ])
        return item.fileURL
    }

    /// Builds candidates from persisted library records only. Imported content is
    /// recorded synchronously, so polling the download folders is unnecessary.
    private func getSchedulableItems(for displayConfig: DisplaySchedulerConfig) -> [SchedulableItem] {
        observeSchedulableLibraryChangesIfNeeded()
        guard isManagedLibraryAvailable() else { return [] }
        var items: [SchedulableItem] = []

        // "播完即换"模式下只获取视频项（静态图片和 Web/Scene 壁纸不支持播完即换）
        // 但如果设置了 webSceneSwitchSeconds，则允许包含 Web/Scene 壁纸
        let onEndMode = displayConfig.isOnEndMode
        let webSceneSwitchEnabled = onEndMode && displayConfig.webSceneSwitchSeconds != nil

        // Share the exact nil/all, []/root-only and explicit-folder policy with UI.
        let folderFilter: (String?) -> Bool = { self.matchesSchedulableFolder($0, for: displayConfig) }

        if displayConfig.includeWallpapers && (!onEndMode || webSceneSwitchEnabled) {
            // Persisted wallpaper download records are the authoritative source.
            for record in WallpaperLibraryService.shared.downloadedWallpapers {
                guard folderFilter(record.folderID) else { continue }
                let url = URL(fileURLWithPath: record.localFilePath)
                let itemID = "wp_dl_\(record.id)"
                guard !isUnavailableSchedulableItem(itemID) else { continue }
                items.append(SchedulableItem(
                    id: itemID,
                    fileURL: url,
                    title: url.deletingPathExtension().lastPathComponent,
                    bakedVideoPath: nil,
                    sceneBakeItemID: nil
                ))
            }
        }

        if displayConfig.includeMedia {
            // 自动切换仅支持能被 VideoWallpaperManager 播放的视频格式
            // 与 applyItem 中的 videoExtensions 保持一致（排除 webm——macOS 原生播放器不稳定）
            let allowedMediaExts = schedulableMediaExtensions

            // 已在 wallpapers 分支添加过的 Workshop 项 ID（当双选时避免重复）
            let existingIDs = Set(items.map(\.id))

            // Downloaded media（包含 Workshop 视频/媒体）
            for record in MediaLibraryService.shared.downloadedItems {
                guard folderFilter(record.folderID) else { continue }
                let url = URL(fileURLWithPath: record.localFilePath)
                let isWorkshop = record.item.id.hasPrefix("workshop_")
                let isAllowedExt = allowedMediaExts.contains(url.pathExtension.lowercased())
                // Imports only create direct video files or `workshop_*` project
                // directories. Do not stat every record just to rediscover that.
                guard isWorkshop || isAllowedExt else { continue }
                let itemID = "media_dl_\(record.id)"
                guard !isUnavailableSchedulableItem(itemID) else { continue }
                // 双选时 wallpapers 分支已添加过，跳过避免重复
                if isWorkshop && displayConfig.includeWallpapers && existingIDs.contains(itemID) {
                    continue
                }
                // Workshop 项优先使用烘焙产物。
                // 但实时渲染模式下，scene 壁纸的烘焙 MP4 仅供锁屏/桌面 poster（见
                // SceneOfflineBakeService.scheduleRealtimeCompanionBake 注释），
                // 不得反向替换桌面实时渲染——否则轮播第二次起会变成播放固定时长的
                // 烘焙视频而非 wallpaper-wgpu 实时渲染。
                // on-end 模式下：如果设置了 webSceneSwitchSeconds（走定时器），允许实时渲染。
                let isRealtimeRenderingEnabled = WaifuXPreferences.shared.bool(forKey: "scene_realtime_rendering_enabled")
                let preferRealtimeForScene = isRealtimeRenderingEnabled && (!onEndMode || webSceneSwitchEnabled)
                var bakedVideoPath: String? = nil
                var sceneBakeItemID: String? = nil
                if isWorkshop,
                   let art = SceneOfflineBakeService.usableCurrentArtifact(from: record) {
                    // Scene and web share the same rule: realtime mode keeps live
                    // rendering; baked MP4 is only used when realtime is off (or
                    // on-end without web/scene timer where live cannot participate).
                    let isWebBake = art.renderer == .wallpaperEngineWeb
                    let preferRealtime = isWebBake
                        ? (isRealtimeRenderingEnabled && (!onEndMode || webSceneSwitchEnabled))
                        : preferRealtimeForScene
                    if !preferRealtime {
                        bakedVideoPath = art.videoPath
                        sceneBakeItemID = record.item.id
                    }
                }

                // "播完即换"模式下跳过 Web 壁纸（由 CLI 渲染，不支持播完即换）
                // 但如果设置了 webSceneSwitchSeconds，则允许包含 Web 壁纸
                if onEndMode && !webSceneSwitchEnabled && url.pathExtension.lowercased() == "web" {
                    continue
                }

                // "播完即换"模式下只保留可通过 VideoWallpaperManager 播放的视频项：
                // 1. 有 bakedVideoPath 的烘焙 mp4 项
                // 2. 直接的视频文件
                // 3. 声明为 video 类型且包含可播放视频的 Workshop 目录
                // 如果设置了 webSceneSwitchSeconds，则放宽限制，允许所有 Workshop 项
                if onEndMode && !webSceneSwitchEnabled {
                    if bakedVideoPath != nil {
                        // 有烘焙视频产物，可播放
                    } else if isAllowedExt {
                        // 可由 AVFoundation 直接播放的视频文件
                    } else if isWorkshop && workshopRecordDeclaresVideo(record) {
                        // 导入/下载时已经保存了 Wallpaper Engine 项目类型，避免在
                        // 每次播完时递归扫描 project 目录验证视频文件。
                    } else {
                        continue
                    }
                }

                items.append(SchedulableItem(
                    id: itemID,
                    fileURL: url,
                    title: record.item.title,
                    bakedVideoPath: bakedVideoPath,
                    sceneBakeItemID: sceneBakeItemID
                ))
            }
        }

        return items
    }

    private func workshopRecordDeclaresVideo(_ record: MediaDownloadRecord) -> Bool {
        record.item.resolutionLabel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("video") == .orderedSame
    }

    private func selectSequential(from items: [SchedulableItem], lastID: String?) -> SchedulableItem? {
        guard let lastID else { return items.first }
        if let index = items.firstIndex(where: { $0.id == lastID }), index + 1 < items.count {
            return items[index + 1]
        }
        return items.first
    }

    /// Selects the same random candidate that the real apply path would see,
    /// without mutating the per-screen random-round state. The caller decides
    /// whether consuming the result should advance `usedItemIDs`.
    private func chooseRandomCandidate(
        from items: [SchedulableItem],
        lastID: String?,
        used: Set<String>
    ) -> (item: SchedulableItem, didResetRound: Bool)? {
        guard !items.isEmpty else { return nil }

        var candidates = items.filter { !used.contains($0.id) }
        let didResetRound = candidates.isEmpty
        if didResetRound {
            candidates = items
        }

        if let lastID,
           candidates.count > 1,
           let lastIndex = candidates.firstIndex(where: { $0.id == lastID }) {
            candidates.remove(at: lastIndex)
        }

        guard let selected = candidates.randomElement() else { return nil }
        return (selected, didResetRound)
    }

    private func selectRandom(from items: [SchedulableItem], lastID: String?, screenID: String) -> SchedulableItem? {
        guard !items.isEmpty else { return nil }

        var used = usedItemIDs[screenID] ?? Set()
        guard let selection = chooseRandomCandidate(
            from: items,
            lastID: lastID,
            used: used
        ) else {
            return nil
        }

        // 如果全部都用过了，重置本轮记录重新开始。
        if selection.didResetRound {
            used.removeAll()
        }

        used.insert(selection.item.id)
        usedItemIDs[screenID] = used
        persistSchedulerState()
        return selection.item
    }

    // MARK: - Persistence

    private func saveConfig() {
        // Keep owner + folders in one record and include ownership in Helper UI snapshots.
        for key in config.displayConfigs.keys where config.displayConfigs[key]?.displayFingerprint == nil {
            config.displayConfigs[key]?.displayFingerprint = displayFingerprints[key]
        }
        if let encoded = try? JSONEncoder().encode(config) {
            WaifuXPreferences.shared.set(encoded, forKey: userDefaultsKey)
        }
        // Never infer ownership from the current occupant of a numeric ID.
        saveDisplayFingerprints()
    }

    private func saveDisplayFingerprints() {
        if let data = try? PropertyListEncoder().encode(displayFingerprints) {
            WaifuXPreferences.shared.set(data, forKey: displayFingerprintsKey)
        }
    }

    private func loadDisplayFingerprints() {
        if let data = WaifuXPreferences.shared.data(forKey: displayFingerprintsKey),
           let decoded = try? PropertyListDecoder().decode([String: String].self, from: data) {
            // The sidecar is legacy evidence only. Once ownership is embedded,
            // stale keys left by a crash between the two writes must not create
            // duplicate owners and prevent recovery on the next launch.
            displayFingerprints = decoded.filter { config.displayConfigs[$0.key] != nil }
        }
    }

    private func loadConfig() {
        if let data = WaifuXPreferences.shared.data(forKey: userDefaultsKey),
           let loadedConfig = try? JSONDecoder().decode(SchedulerConfig.self, from: data) {
            config = loadedConfig
        }
    }
}
