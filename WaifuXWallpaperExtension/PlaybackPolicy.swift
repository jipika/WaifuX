//  播放策略决策器 — 完整的阶梯式策略系统
//
//  参考 Phosphene (MIT) 的实现，增加了亮度阈值、游戏模式检测、
//  FPS 阶梯生成和 PowerMonitor 集成。

import Foundation

/// 壁纸播放行为策略枚举。
/// rawValue 越大越严格，支持 Comparable 比较。
enum PlaybackPolicy: Int, Sendable, Comparable {
    case full = 0
    case reduced = 1
    case minimal = 2
    case paused = 3

    static func < (lhs: PlaybackPolicy, rhs: PlaybackPolicy) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Decode one coherent snapshot. The mirroring source is *not* evidence
    /// that an overlay is actually covering this display.
    struct Preferences: Decodable, Equatable, Sendable {
        var userPaused = false
        var pauseOnBattery = false
        var alwaysPauseDesktop = true
        var pauseWhenOccluded = false
        var desktopOccluded = false
        var pausedDisplayIDs: Set<UInt32> = []
        var mutedDisplayIDs: Set<UInt32> = []
        var desktopOwnerPID: Int32?
        var desktopOwnedDisplayIDs: Set<UInt32>?

        private enum CodingKeys: String, CodingKey {
            case userPaused, pauseOnBattery, alwaysPauseDesktop, pauseWhenOccluded, desktopOccluded
            case pausedDisplayIDs, mutedDisplayIDs, desktopOwnerPID, desktopOwnedDisplayIDs
        }

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            userPaused = try values.decodeIfPresent(Bool.self, forKey: .userPaused) ?? false
            pauseOnBattery = try values.decodeIfPresent(Bool.self, forKey: .pauseOnBattery) ?? false
            alwaysPauseDesktop = try values.decodeIfPresent(Bool.self, forKey: .alwaysPauseDesktop) ?? true
            pauseWhenOccluded = try values.decodeIfPresent(Bool.self, forKey: .pauseWhenOccluded) ?? false
            desktopOccluded = try values.decodeIfPresent(Bool.self, forKey: .desktopOccluded) ?? false
            pausedDisplayIDs = try values.decodeIfPresent(Set<UInt32>.self, forKey: .pausedDisplayIDs) ?? []
            mutedDisplayIDs = try values.decodeIfPresent(Set<UInt32>.self, forKey: .mutedDisplayIDs) ?? []
            if values.contains(.desktopOwnerPID) || values.contains(.desktopOwnedDisplayIDs) {
                // Partial, null or corrupt new evidence must not silently enable
                // the legacy, all-displays fallback or drop explicit pauses.
                desktopOwnerPID = try? values.decode(Int32.self, forKey: .desktopOwnerPID)
                desktopOwnedDisplayIDs = (try? values.decode(Set<UInt32>.self, forKey: .desktopOwnedDisplayIDs)) ?? []
            }
        }

        func desktopCovered(_ displayID: UInt32?, helperPIDs: Set<Int32>) -> Bool {
            if desktopOwnerPID == nil, desktopOwnedDisplayIDs == nil {
                return !helperPIDs.isEmpty && alwaysPauseDesktop
            }
            guard let owner = desktopOwnerPID, owner > 0, helperPIDs.contains(owner),
                  let displayID, displayID != 0 else { return false }
            return desktopOwnedDisplayIDs?.contains(displayID) == true
        }
    }

    /// Only distributed lock notifications and the current login session own
    /// this value. CGSession may still report the previous state during a switch.
    struct Session: Sendable {
        private(set) var locked: Bool?
        private var lastNotification: TimeInterval?

        static func lockSample(_ values: [String: Any]?) -> Bool? {
            if let locked = values?["CGSSessionScreenIsLocked"] as? Bool { return locked }
            guard values?["kCGSSessionOnConsoleKey"] as? Bool == true,
                  values?["kCGSessionLoginDoneKey"] as? Bool == true else { return nil }
            return false
        }

        mutating func notified(locked: Bool, uptime: TimeInterval) {
            self.locked = locked
            lastNotification = uptime
        }

        mutating func reconcile(locked sample: Bool?, uptime: TimeInterval) {
            guard let sample else { return }
            if let lastNotification, uptime - lastNotification < 3 { return }
            locked = sample
        }
    }

    struct Context: Sendable {
        let displayID: UInt32?
        let role: WallpaperContextRole
        var mode = "active"
        var activity = "active"
    }

    /// Only pass installed renderers here: an acquire placeholder, a failed
    /// setup, a preview or a context on another display cannot replace the sole
    /// route to the lock screen. Keep unclassified contexts compatible.
    static func policies(
        for contexts: [Context], session: Session, isDisplayAsleep: Bool,
        preferences: Preferences, helperPIDs: Set<Int32>, power: PowerMonitor.PowerState
    ) -> [PlaybackPolicy] {
        guard !isDisplayAsleep else { return Array(repeating: .paused, count: contexts.count) }
        let desktops = Set(contexts.filter { $0.role == .desktop }.compactMap(\.displayID))
        let locks = Set(contexts.filter { $0.role == .lockScreen }.compactMap(\.displayID))
        // Cold start while locked and CGSession unreadable: raw mode is a
        // display-local fallback only until the first authoritative observation.
        let lockHints = Set(contexts.filter { $0.role != .preview && $0.mode == "locked" }.compactMap(\.displayID))
        return contexts.map { context in
            let id = context.displayID
            let locked = session.locked ?? (id.map { lockHints.contains($0) } ?? (context.mode == "locked"))
            if let id, id != 0, desktops.contains(id), locks.contains(id) {
                if locked && context.role == .desktop { return .paused }
                if !locked && context.role == .lockScreen { return .paused }
            }
            let covered = preferences.desktopCovered(id, helperPIDs: helperPIDs)
            // A previously covered desktop can be left in idle/suspended even
            // while the Helper is alive on a different display. Likewise, its
            // old activity must never suppress a shared route at screen lock.
            let selfHosted = !covered && context.role != .preview
            let mode = effectivePresentationMode(agentMode: context.mode, isScreenLocked: locked,
                                                 hostUnavailable: selfHosted)
            return compute(
                presentationMode: mode,
                activityState: selfHosted || (locked && context.role != .preview) ? "active" : context.activity,
                userPaused: preferences.userPaused || id.map { preferences.pausedDisplayIDs.contains($0) } == true,
                alwaysPauseDesktop: covered,
                pauseWhenOccluded: preferences.pauseWhenOccluded,
                desktopOccluded: preferences.desktopOccluded,
                powerState: power,
                pauseOnBattery: preferences.pauseOnBattery
            )
        }
    }

    /// WallpaperAgent updates the desktop and lock-screen instances separately.
    /// A covered desktop update must not replace the visible lock-screen policy.
    static func effectivePresentationMode(
        agentMode: String,
        isScreenLocked: Bool,
        hostUnavailable: Bool
    ) -> String {
        if isScreenLocked { return "locked" }
        if hostUnavailable { return "active" }
        // Unlock notifications can arrive before the agent updates its last
        // locked instance; do not keep playing that stale lock-screen mode.
        return agentMode == "locked" ? "default" : agentMode
    }

    /// 综合评估所有条件并返回最严格的适用策略。
    ///
    /// `alwaysPauseDesktop`: 为 true 时壁纸仅在锁屏播放。
    /// 桌面（解锁状态）时暂停。
    ///
    /// 锁屏页面不会自行降低 FPS — 只有电源/热条件才会。
    static func compute(
        presentationMode: String,
        activityState: String,
        userPaused: Bool,
        alwaysPauseDesktop: Bool,
        pauseWhenOccluded: Bool,
        desktopOccluded: Bool,
        thermalState: ProcessInfo.ThermalState,
        isOnBattery: Bool,
        batteryLevel: Int,
        isGameModeActive: Bool = false,
        displayBrightness: Float = 1.0,
        isLowPowerMode: Bool = false,
        pauseOnBattery: Bool = false
    ) -> PlaybackPolicy {
        var worst: PlaybackPolicy = .full

        // --- paused 层级 ---
        if userPaused { worst = max(worst, .paused) }
        if thermalState == .critical { worst = max(worst, .paused) }
        if batteryLevel < 10 { worst = max(worst, .paused) }
        if activityState.contains("suspended") { worst = max(worst, .paused) }
        if presentationMode == "idle" { worst = max(worst, .paused) }
        if isGameModeActive { worst = max(worst, .paused) }
        // 用户主动开启「使用电池时暂停」后，电池供电与系统低功耗模式都直接暂停。
        // 这是用户已经打开的省电开关的语义，扩展此前只做 .reduced（且没有实际降帧）。
        if pauseOnBattery, isOnBattery || isLowPowerMode { worst = max(worst, .paused) }
        // 用户将背光调到 ~0。显示器技术上仍"唤醒"所以 screensDidSleep 不会触发，
        // WallpaperAgent 也不会切换到 "idle"，但用户看不到任何画面。
        if displayBrightness < PowerMonitor.PowerState.brightnessPauseThreshold {
            worst = max(worst, .paused)
        }
        // 桌面遮挡与锁屏无关 — 锁屏上壁纸始终完全可见。
        if pauseWhenOccluded, desktopOccluded, presentationMode != "locked" { worst = max(worst, .paused) }
        if alwaysPauseDesktop, presentationMode != "locked" { worst = max(worst, .paused) }

        // --- minimal 层级 ---
        if thermalState == .serious { worst = max(worst, .minimal) }
        if isOnBattery, batteryLevel < 20 { worst = max(worst, .minimal) }

        // --- reduced 层级 ---
        if thermalState == .fair { worst = max(worst, .reduced) }
        if isOnBattery { worst = max(worst, .reduced) }

        return worst
    }

    /// 从源帧率生成 FPS 阶梯。
    ///
    /// 反复减半直到结果 ≤ 15 fps。始终生成至少 2 个阶梯。
    /// 示例: 120 → [120, 60, 30, 15], 60 → [60, 30, 15], 30 → [30, 15], 24 → [24, 12]
    static func fpsTiers(from sourceFPS: Int) -> [Int] {
        guard sourceFPS > 0 else { return [] }
        var tiers = [sourceFPS]
        var current = sourceFPS
        while current > 15 {
            current /= 2
            tiers.append(current)
        }
        if tiers.count < 2 {
            tiers.append(current / 2)
        }
        return tiers
    }

    /// 便捷重载，解包 `PowerMonitor.PowerState`。
    static func compute(
        presentationMode: String,
        activityState: String,
        userPaused: Bool,
        alwaysPauseDesktop: Bool,
        pauseWhenOccluded: Bool,
        desktopOccluded: Bool,
        powerState: PowerMonitor.PowerState,
        pauseOnBattery: Bool = false
    ) -> PlaybackPolicy {
        compute(
            presentationMode: presentationMode,
            activityState: activityState,
            userPaused: userPaused,
            alwaysPauseDesktop: alwaysPauseDesktop,
            pauseWhenOccluded: pauseWhenOccluded,
            desktopOccluded: desktopOccluded,
            thermalState: powerState.thermalState,
            isOnBattery: powerState.isOnBattery,
            batteryLevel: powerState.batteryLevel,
            isGameModeActive: powerState.isGameModeActive,
            displayBrightness: powerState.displayBrightness,
            isLowPowerMode: powerState.isLowPowerMode,
            pauseOnBattery: pauseOnBattery
        )
    }
}
