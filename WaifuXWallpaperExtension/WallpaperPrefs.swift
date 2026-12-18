//  Extension-side reader for shared preferences written by the main app.
//  以及 extension 状态写入（isActive），供 App 读取。
//
//  线程安全 via OSAllocatedUnfairLock。扩展统一在 prefsChanged 回调中刷新偏好和播放策略。
//
//  参考 Phosphene (MIT) 的实现。

import Foundation
import os

final class WallpaperPrefs: @unchecked Sendable {
    static let shared = WallpaperPrefs()

    typealias PrefsFile = PlaybackPolicy.Preferences

    private struct ContextState: Codable {
        var displayID: UInt32
        var videoID: String?
        var videoName: String?
    }

    /// 扩展 → 宿主的状态文件。pid/updatedAt/lastError 是心跳字段：
    /// 宿主读到 isActive=true 但 pid 已死时可立即清理残留，不必等 20s 复核。
    /// 新字段全部 optional，旧宿主/旧扩展双向兼容。
    private struct StateFile: Codable {
        var isActive: Bool
        var currentVideoID: String?
        var currentVideoName: String?
        var contexts: [ContextState]?
        var pid: Int32? = nil
        var updatedAt: TimeInterval? = nil
        var lastError: String? = nil
    }

    private let lock = OSAllocatedUnfairLock(initialState: PrefsFile())
    /// 上次已写入日志的 videoID，用于 `updateCurrentVideo` 只记录真实变化。
    private let lastLoggedVideoIDLock = OSAllocatedUnfairLock<String?>(initialState: nil)

    private static let cachedContainerURL = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// 进程级缓存 App Group 容器路径：避免每次日志写入/命令轮询都发起 containermanagerd XPC。
    static var sharedContainerURL: URL? {
        if let cached = cachedContainerURL.withLock({ $0 }) {
            return cached
        }
        guard let resolved = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.waifux.app") else {
            return nil
        }
        cachedContainerURL.withLock { if $0 == nil { $0 = resolved } }
        return resolved
    }

    private static var prefsURL: URL? {
        sharedContainerURL?.appendingPathComponent("waifux-wallpaper-prefs.json")
    }

    private static var stateURL: URL? {
        sharedContainerURL?.appendingPathComponent("waifux-wallpaper-state.json")
    }

    private init() { reload() }

    // MARK: - Public (Prefs — app → extension)

    /// 一次读取整份快照，避免把两次发布的 desktopOwnerPID 与 desktopOwnedDisplayIDs 混用。
    var playbackPreferences: PrefsFile { lock.withLock { $0 } }

    /// 指定 displayID 是否应静音
    func isDisplayMuted(_ displayID: UInt32) -> Bool {
        lock.withLock { $0.mutedDisplayIDs.contains(displayID) }
    }

    // MARK: - Public (State — extension → app)

    /// 扩展获得或失去活跃壁纸上下文时调用
    func setActive(_ active: Bool) {
        let videoID = active ? WallpaperState.shared.currentVideoID : nil
        let contexts = active ? buildContextStates() : nil
        writeState(StateFile(isActive: active, currentVideoID: videoID, currentVideoName: nil, contexts: contexts))
        extLog("[WallpaperPrefs] setActive(\(active), video: \(videoID ?? "nil"))")
    }

    /// 活动壁纸变化时调用（扩展已激活状态）
    func updateCurrentVideo() {
        let videoID = WallpaperState.shared.currentVideoID
        let contexts = buildContextStates()
        writeState(StateFile(isActive: true, currentVideoID: videoID, currentVideoName: nil, contexts: contexts))
        // 只有 videoID 真正变化才记录：这个入口在同步/刷新时会被反复调用，
        // 无条件打点曾贡献两万多行重复日志。
        let changed = lastLoggedVideoIDLock.withLock { last -> Bool in
            guard last != videoID else { return false }
            last = videoID
            return true
        }
        if changed {
            extLog("[WallpaperPrefs] updateCurrentVideo(\(videoID ?? "nil"))")
        }
    }

    /// 渲染/切换失败时附加 lastError 写入 state；宿主读到后落日志。
    /// 正常路径的 setActive/updateCurrentVideo 会覆盖清空旧错误。
    func reportError(_ message: String) {
        let active = WallpaperState.shared.activeContextCount > 0
        let videoID = active ? WallpaperState.shared.currentVideoID : nil
        let contexts = active ? buildContextStates() : nil
        writeState(StateFile(isActive: active, currentVideoID: videoID, currentVideoName: nil, contexts: contexts,
                             lastError: message))
        extLog("[WallpaperPrefs] reportError(\(message))")
    }

    private func writeState(_ state: StateFile) {
        var stamped = state
        stamped.pid = ProcessInfo.processInfo.processIdentifier
        stamped.updatedAt = Date().timeIntervalSince1970
        guard let data = try? JSONEncoder().encode(stamped),
              let url = Self.stateURL else { return }
        try? data.write(to: url, options: .atomic)
        postStateNotification()
    }

    private func buildContextStates() -> [ContextState] {
        WallpaperState.shared.activeDisplayContexts().map { ctx in
            ContextState(displayID: ctx.displayID, videoID: ctx.videoID, videoName: nil)
        }
    }

    // MARK: - I/O

    func reload() {
        guard let url = Self.prefsURL,
              let data = try? Data(contentsOf: url),
              !data.isEmpty else { return }
        let decoded: PrefsFile
        do {
            decoded = try JSONDecoder().decode(PrefsFile.self, from: data)
        } catch {
            extLogThrottled(key: "prefs.decodeError", interval: 60,
                            "[WallpaperPrefs] ⚠️ 解码 waifux-wallpaper-prefs.json 失败: \(error)")
            return
        }
        lock.withLock { state in
            let changed = state != decoded
            guard changed else { return }
            state = decoded
        }
    }

    private func postStateNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName("com.waifux.app.wallpaper.stateChanged" as CFString),
            nil, nil, true
        )
    }
}
