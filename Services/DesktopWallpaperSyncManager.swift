import Foundation
import AppKit
import Darwin

/// 旧的路径只是恢复线索。一个新请求即使选回同一个作品，也不能复用上个请求的写入权限。
struct DesktopPosterRegistration: Equatable {
    let generation: UInt64
    let fingerprint: String
    let url: URL
    let videoPoster: URL?

    func matches(generation: UInt64, fingerprint: String) -> Bool {
        self.generation == generation && self.fingerprint == fingerprint
    }

    func videoCandidate(for current: URL?) -> URL? {
        guard let current, videoPoster == current else { return nil }
        // 已落盘的槽位副本可以用于远程封面，但必须知道它来自哪张图。
        if url.isFileURL, FileManager.default.fileExists(atPath: url.path) { return url }
        return current.isFileURL && FileManager.default.fileExists(atPath: current.path) ? current : nil
    }
}

/// 一个提交只允许一次当前 Space 回退。时钟由调用方传入，休眠或主线程繁忙后不补过期写入。
struct DesktopReadbackPolicy {
    enum Action { case wait, retry, confirmed, expired, abandoned }
    var retried = false

    mutating func next(elapsed: Duration, matches: Bool, current: Bool) -> Action {
        guard current else { return .abandoned }
        if matches { return .confirmed }
        if elapsed >= .seconds(2) { return .expired }
        if !retried && elapsed >= .milliseconds(600) {
            retried = true
            return .retry
        }
        return .wait
    }
}

/// 系统壁纸写入的空间安全策略（纯逻辑，供隔离回归单测）：
/// macOS 不会回收写入 `Store/Index.plist -> Spaces` 的历史临时全屏 Space UUID；
/// 任何全屏/分屏/系统 Space（`type != 0`）写入都会让 `Index.plist` 单调膨胀，
/// 最终导致调度中心（三指上滑）时 `WallpaperAgent` 全量编解码与日志风暴飙高 CPU。
enum DesktopSpaceWriteDecision: Equatable, Sendable {
    /// 允许使用 `NSWorkspaceDesktopImageAllSpacesKey` 批量同步（仅当所有托管显示器上
    /// 全部 Space 均为普通用户桌面 `type == 0`，且目标屏存在 ≥ 2 个桌面 Space 时）。
    case allSpaces
    /// 仅写当前激活的普通桌面 Space（禁止带 `NSWorkspaceDesktopImageAllSpacesKey`）。
    case currentSpaceOnly
    /// 当前目标屏处于全屏/分屏/系统 Space（`type != 0`），延迟写入，等切回用户桌面再同步。
    case deferOffDesktop
}

enum DesktopSpaceWritePolicy {
    static let userSpaceType = 0

    static func decide(
        rows: [[String: Any]]?,
        displayUUID: String?,
        preferAllSpaces: Bool
    ) -> DesktopSpaceWriteDecision {
        guard let rows, !rows.isEmpty else {
            // SkyLight 不可用时对全空间选项 fail-closed，只写当前 Space，避免向全屏空间扩散。
            return .currentSpaceOnly
        }
        guard let targetRow = matchingDisplayRow(in: rows, displayUUID: displayUUID) else {
            return .currentSpaceOnly
        }
        guard let currentSpace = targetRow["Current Space"] as? [String: Any],
              spaceType(of: currentSpace) == userSpaceType else {
            return .deferOffDesktop
        }
        guard preferAllSpaces else {
            return .currentSpaceOnly
        }
        guard allManagedSpacesAreUserDesktops(in: rows),
              let targetSpaces = targetRow["Spaces"] as? [[String: Any]],
              targetSpaces.count >= 2 else {
            return .currentSpaceOnly
        }
        return .allSpaces
    }

    private static func matchingDisplayRow(
        in rows: [[String: Any]],
        displayUUID: String?
    ) -> [String: Any]? {
        if let displayUUID, !displayUUID.isEmpty,
           let matched = rows.first(where: {
               ($0["Display Identifier"] as? String)?.caseInsensitiveCompare(displayUUID) == .orderedSame
           }) {
            return matched
        }
        // 关闭「显示器具有单独的空间」时，SkyLight 仅返回一条 Display Identifier == "Main" 的共享记录。
        if rows.count == 1,
           (rows[0]["Display Identifier"] as? String)?.caseInsensitiveCompare("Main") == .orderedSame {
            return rows[0]
        }
        return nil
    }

    private static func allManagedSpacesAreUserDesktops(in rows: [[String: Any]]) -> Bool {
        for row in rows {
            guard let currentSpace = row["Current Space"] as? [String: Any],
                  spaceType(of: currentSpace) == userSpaceType,
                  let spaces = row["Spaces"] as? [[String: Any]],
                  !spaces.isEmpty else {
                return false
            }
            if spaces.contains(where: { spaceType(of: $0) != userSpaceType }) {
                return false
            }
        }
        return true
    }

    private static func spaceType(of space: [String: Any]) -> Int? {
        if let number = space["type"] as? NSNumber {
            return number.intValue
        }
        return space["type"] as? Int
    }
}

/// 桌面壁纸跨 Space 同步管理器
///
/// macOS 的 `NSWorkspace.setDesktopImageURL` 默认只更新当前 active Space 的壁纸。
/// 即使传入 `NSWorkspaceDesktopImageAllSpacesKey: true` 写入所有已有 Spaces，
/// 用户后续新建的 Space 或异常状态下的 Space 仍可能不同步。
///
/// 解决思路：
/// 1. 监听 `activeSpaceDidChangeNotification`，当用户切换到另一个 Space 时，
///    自动将每个屏幕最后设置的壁纸重新应用到新的 active Space。
/// 2. 作为备用，在应用重新变为活跃时（applicationDidBecomeActive）也执行一次同步，
///    因为 `activeSpaceDidChangeNotification` 在应用后台时可能不可靠。
@MainActor
final class DesktopWallpaperSyncManager {
    static let shared = DesktopWallpaperSyncManager()
    static let registrationDidChangeNotification = Notification.Name("com.waifux.desktopRegistrationDidChange")

    /// 每个屏幕最后通过 WaifuX 设置的静态壁纸 URL（key 为 screenID）
    private var lastSetImageURLByScreen: [String: URL] = [:]
    private var registrations: [String: DesktopPosterRegistration] = [:]
    private struct WriteCheck {
        let token: UUID
        let target: DesktopPosterRegistration
        let task: Task<Bool, Never>
        var pending = true
    }
    private var checks: [String: WriteCheck] = [:]

    private func cancelCheck(_ id: String) {
        checks.removeValue(forKey: id)?.task.cancel()
    }

    func cancelWriteCheck(for screen: NSScreen) {
        cancelCheck(screen.wallpaperScreenIdentifier)
    }

    func isRegisteredDesktopCopy(_ url: URL) -> Bool {
        lastSetImageURLByFingerprint.values.contains(url) || checks.values.contains { $0.pending && $0.target.url == url }
    }

    static func permitsWrite(to screen: NSScreen) -> Bool {
        guard !BackgroundRuntimeRole.isIsolatedTest, !Task.isCancelled else { return false }
        let video = VideoWallpaperManager.shared
        return video.isSystemWallpaperSyncEnabled && !video.isScreenLocked
            && !video.shouldPreserveLockScreenWallpaperSelection && NSScreen.screens.contains {
                $0.wallpaperScreenIdentifier == screen.wallpaperScreenIdentifier
                    && $0.wallpaperScreenFingerprint == screen.wallpaperScreenFingerprint
            }
    }

    /// 同步入口先发出写入。需要首帧屏障的调用方等待同一份结果，其余路径由后台任务确认。
    func monitorWrite(_ url: URL, on screen: NSScreen, options: [NSWorkspace.DesktopImageOptionKey: Any],
                      before: URL?, alreadyRetried: Bool, isCurrent: @escaping @MainActor () -> Bool) {
        let id = screen.wallpaperScreenIdentifier
        cancelCheck(id)
        let target = DesktopPosterRegistration(
            generation: WallpaperCrossTypeTransitionCoordinator.shared.generation(for: id),
            fingerprint: screen.wallpaperScreenFingerprint, url: url, videoPoster: nil)
        let start = ContinuousClock.now
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.checks[id]?.token == token { self?.checks[id]?.pending = false }
            }
            var policy = DesktopReadbackPolicy(retried: alreadyRetried)
            let workspace = NSWorkspace.shared
            while !Task.isCancelled {
                let generation = WallpaperCrossTypeTransitionCoordinator.shared.generation(for: id)
                guard target.matches(generation: generation, fingerprint: screen.wallpaperScreenFingerprint),
                      isCurrent(), Self.permitsWrite(to: screen),
                      Self.allowsCurrentSpaceWrite(for: screen) else { return false }
                let actual = workspace.desktopImageURL(for: screen)
                switch policy.next(elapsed: start.duration(to: .now), matches: Self.desktopPathsMatch(actual, url),
                                   current: !Task.isCancelled) {
                case .confirmed: return true
                case .abandoned: return false
                case .expired:
                    AppLogger.error(.wallpaper, "桌面底图读回超时", metadata: [
                        "screenID": id, "before": before?.path ?? "nil", "expected": url.path,
                        "actual": actual?.path ?? "nil", "singleSpaceFallback": policy.retried
                    ])
                    return false
                case .retry:
                    guard FileManager.default.fileExists(atPath: url.path) else { return false }
                    do {
                        try workspace.setDesktopImageURL(url, for: screen, options: options)
                    } catch {
                        AppLogger.error(.wallpaper, "桌面底图回退写入失败", metadata: [
                            "screenID": id, "expected": url.path, "actual": actual?.path ?? "nil",
                            "error": error.localizedDescription
                        ])
                    }
                case .wait: break
                }
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return false }
            }
            return false
        }
        checks[id] = WriteCheck(token: token, target: target, task: task)
    }

    func confirmed(_ url: URL, on screens: [NSScreen]) async -> Bool {
        let pending = screens.compactMap { checks[$0.wallpaperScreenIdentifier] }
        guard !screens.isEmpty, pending.count == screens.count,
              pending.allSatisfy({ $0.target.url == url }) else { return false }
        let tasks = pending.map(\.task)
        return await withTaskCancellationHandler {
            for task in tasks {
                guard await task.value else { return false }
            }
            return !Task.isCancelled && zip(screens, pending).allSatisfy { screen, check in
                let id = screen.wallpaperScreenIdentifier
                return checks[id]?.token == check.token && Self.permitsWrite(to: screen)
                    && Self.allowsCurrentSpaceWrite(for: screen) && check.target.matches(
                    generation: WallpaperCrossTypeTransitionCoordinator.shared.generation(for: id),
                    fingerprint: screen.wallpaperScreenFingerprint)
                    && Self.desktopPathsMatch(NSWorkspace.shared.desktopImageURL(for: screen), url)
            }
        } onCancel: {
            for task in tasks { task.cancel() }
        }
    }

    private func canReplayRegistration(on screen: NSScreen) -> Bool {
        let id = screen.wallpaperScreenIdentifier
        let generation = WallpaperCrossTypeTransitionCoordinator.shared.generation(for: id)
        if let registration = registrations[id] {
            return registration.matches(generation: generation, fingerprint: screen.wallpaperScreenFingerprint)
        }
        // Helper 刚启动时允许恢复静态图。动态渲染接管后，等这一代自己的封面。
        return generation == 0 && WallpaperScreenIdentity.value(in: staticSourceByFingerprint,
            forFingerprint: screen.wallpaperScreenFingerprint) != nil && !WallpaperEngineXBridge.shared.isManaging(screen: screen)
            && !VideoWallpaperManager.shared.hasActiveWallpaper(on: screen)
    }

    private static let skyLightLibrary = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

    /// 只读查询 SkyLight 托管空间拓扑，决定本次系统壁纸写入模式。
    /// 绝不修改或触碰 `Store/Index.plist`。
    static func spaceWriteDecision(for screen: NSScreen, preferAllSpaces: Bool) -> DesktopSpaceWriteDecision {
        guard let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              displayID != 0,
              let library = skyLightLibrary,
              let uuidAddress = dlsym(library, "CGDisplayCreateUUIDFromDisplayID"),
              let mainAddress = dlsym(library, "CGSMainConnectionID"),
              let spacesAddress = dlsym(library, "CGSCopyManagedDisplaySpaces") else {
            return DesktopSpaceWritePolicy.decide(rows: nil, displayUUID: nil, preferAllSpaces: preferAllSpaces)
        }
        let makeUUID = unsafeBitCast(uuidAddress, to: (@convention(c) (UInt32) -> UnsafeRawPointer?).self)
        let displayUUID: String?
        if let pointer = makeUUID(displayID) {
            let uuid = Unmanaged<CFUUID>.fromOpaque(pointer).takeRetainedValue()
            displayUUID = CFUUIDCreateString(nil, uuid) as String
        } else {
            displayUUID = nil
        }
        let main = unsafeBitCast(mainAddress, to: (@convention(c) () -> UInt32).self)
        let spaces = unsafeBitCast(spacesAddress, to: (@convention(c) (UInt32) -> UnsafeRawPointer?).self)
        let rows: [[String: Any]]?
        if let pointer = spaces(main()) {
            rows = Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue() as? [[String: Any]]
        } else {
            rows = nil
        }
        return DesktopSpaceWritePolicy.decide(
            rows: rows,
            displayUUID: displayUUID,
            preferAllSpaces: preferAllSpaces
        )
    }

    static func allowsCurrentSpaceWrite(for screen: NSScreen) -> Bool {
        spaceWriteDecision(for: screen, preferAllSpaces: false) != .deferOffDesktop
    }
    private var staticSourceByFingerprint: [String: URL] = [:]
    private var cropTasks: [String: Task<Void, Never>] = [:]
    private var cropGenerations: [String: UUID] = [:]
    private static let sourceStateKey = "desktop_wallpaper_static_sources_v1"
    /// 每个物理显示器指纹最后设置的静态壁纸 URL，用于外接屏重连后 screenID 变化时恢复。
    private var lastSetImageURLByFingerprint: [String: URL] = [:]
    private var lastPersistedSourceData: Data?
    private var lastPersistedFingerprintJSON: String?

    /// 每个屏幕最后设置的选项
    private var lastOptionsByScreen: [String: [NSWorkspace.DesktopImageOptionKey: Any]] = [:]
    /// 每个物理显示器指纹最后设置的选项。
    private var lastOptionsByFingerprint: [String: [NSWorkspace.DesktopImageOptionKey: Any]] = [:]
    /// WaifuX 接管前的系统壁纸快照（按物理指纹持久化）。关闭 ownership 时用于还原。
    private var originalImageURLByFingerprint: [String: URL] = [:]

    /// 记录最后一次尝试同步的时间，避免过于频繁的重复同步
    private var lastSyncTime: Date?
    private let minimumSyncInterval: TimeInterval = 0.5
    /// 用于 Space 切换的 debounce，快速连续切换时只保留最后一次
    private var pendingSyncWorkItem: DispatchWorkItem?
    /// 节流期间合并一次尾沿同步，不能丢掉最后切入的 Space。
    private var pendingThrottledSyncWorkItem: DispatchWorkItem?
    private var pendingScreenChangeWorkItem: DispatchWorkItem?
    private var pendingActivationSyncWorkItem: DispatchWorkItem?
    /// 标记“应用重新激活时确实需要做一次恢复性同步”。
    /// 仅在显示器参数变化/系统唤醒等场景置为 true，避免普通前后台切换也去重写桌面壁纸。
    private var requiresActivationRecoverySync = false

    /// 持久化键：`{displayIdentity: imageURLString}` JSON。
    /// 用于外接屏断开重连（App 可能已被系统杀掉重启）后判断该屏是否曾由 App 设过壁纸。
    private static let fingerprintStateKey = "desktop_wallpaper_sync_fingerprint_state_v1"
    private static let originalFingerprintStateKey = "desktop_wallpaper_sync_original_fingerprint_state_v1"

    private init() {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.observe { [weak self] snapshot in
                guard let self, let values = snapshot["desktop"] as? [String: Any] else { return }
                lastSetImageURLByScreen = (values["screens"] as? [String: String] ?? [:]).compactMapValues(URL.init(string:))
                lastSetImageURLByFingerprint = (values["fingerprints"] as? [String: String] ?? [:]).compactMapValues(URL.init(string:))
            }
            return
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleActiveSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        // 系统唤醒后同步壁纸到所有显示器（外接显示器可能延迟枚举）
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleScreensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        // 恢复持久化的指纹 -> 壁纸 URL 映射，供外接屏重连后判断是否曾由 App 设过壁纸
        if let data = WaifuXPreferences.shared.data(forKey: Self.sourceStateKey),
           let paths = try? JSONDecoder().decode([String: URL].self, from: data) {
            staticSourceByFingerprint = paths
        }
        NotificationCenter.default.addObserver(self, selector: #selector(handleCropChanged(_:)),
            name: DisplayCropSettingsStore.cropDidChangeNotification, object: nil)

        loadFingerprintState()
        loadOriginalFingerprintState()
        purgeLegacyRendererCaptureState()
    }

    func backgroundSnapshot() -> [String: Any] {
        ["screens": Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
            imageURL(for: screen).map { (screen.wallpaperScreenIdentifier, $0.absoluteString) }
        }), "fingerprints": lastSetImageURLByFingerprint.merging(staticSourceByFingerprint) { _, source in source }.mapValues(\.absoluteString)]
    }

    /// 在 WaifuX 首次改写某屏系统壁纸前，记录当时的系统桌面图。
    func captureOriginalSystemWallpaperIfNeeded(for screens: [NSScreen]) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("desktop.capture", ["screens": screens]); return }
        var changed = false
        for screen in screens {
            let fingerprint = screen.wallpaperScreenFingerprint
            guard originalImageURLByFingerprint[fingerprint] == nil,
                  let imageURL = NSWorkspace.shared.desktopImageURL(for: screen),
                  imageURL.isFileURL else {
                continue
            }
            originalImageURLByFingerprint[fingerprint] = imageURL
            changed = true
        }
        if changed {
            persistOriginalFingerprintState()
        }
    }

    /// 恢复指定显示器在 WaifuX 接管前的系统壁纸；没有可用快照时只清理 WaifuX 的同步记录。
    func restoreOriginalSystemWallpaper(for screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("desktop.restore", ["screen": screen]); return }

        let fingerprint = screen.wallpaperScreenFingerprint
        defer {
            originalImageURLByFingerprint.removeValue(forKey: fingerprint)
            clearRegistration(for: screen)
            persistOriginalFingerprintState()
        }

        guard let imageURL = originalImageURLByFingerprint[fingerprint],
              FileManager.default.fileExists(atPath: imageURL.path) else {
            return
        }

        let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
            .allowClipping: true
        ]
        do {
            try NSWorkspace.shared.setDesktopImageURLForAllSpaces(imageURL, for: screen, options: fillOptions, restoringOriginal: true)
        } catch {
            AppLogger.error(.wallpaper, "Failed to restore original system wallpaper", metadata: [
                "screen": screen.localizedName,
                "error": error.localizedDescription
            ])
        }
    }

    private func persistOriginalFingerprintState() {
        let state = originalImageURLByFingerprint.mapValues(\.absoluteString)
        if state.isEmpty {
            WaifuXPreferences.shared.removeObject(forKey: Self.originalFingerprintStateKey)
        } else if let data = try? JSONEncoder().encode(state) {
            WaifuXPreferences.shared.set(data, forKey: Self.originalFingerprintStateKey)
        }
    }

    private func loadOriginalFingerprintState() {
        guard let data = WaifuXPreferences.shared.data(forKey: Self.originalFingerprintStateKey),
              let state = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        originalImageURLByFingerprint = state.reduce(into: [:]) { result, entry in
            guard let url = URL(string: entry.value), url.isFileURL else { return }
            result[entry.key] = url
        }
    }

    /// 注册一次静态壁纸设置，后续 Space 切换时会自动同步
    /// - Parameters:
    ///   - url: 壁纸图片 URL
    ///   - screen: 目标屏幕；nil 表示注册到所有当前屏幕
    ///   - options: 设置选项
    func registerWallpaperSet(_ url: URL, for screen: NSScreen? = nil, options: [NSWorkspace.DesktopImageOptionKey: Any] = [:], sourceURL: URL? = nil, videoPoster: URL? = nil) {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return }
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("desktop.register", ["url": url, "screen": screen, "options": Dictionary(uniqueKeysWithValues: options.map { ($0.key.rawValue, $0.value) })]); return }
        // 系统壁纸同步关闭时禁止注册，防止后续 Space 切换时绕开关闭状态重新写入系统壁纸。
        guard VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled else {
            print("[DesktopWallpaperSyncManager] 🧊 系统壁纸同步已关闭，跳过注册")
            return
        }
        if #available(macOS 26.0, *),
           VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection {
            print("[DesktopWallpaperSyncManager] 🔒 动态锁屏已启用，跳过静态桌面壁纸注册")
            return
        }

        let targetScreens: [NSScreen]
        if let screen = screen {
            targetScreens = [screen]
        } else {
            targetScreens = NSScreen.screens
        }

        for targetScreen in targetScreens {
            let screenID = targetScreen.wallpaperScreenIdentifier
            let fingerprint = targetScreen.wallpaperScreenFingerprint
            let previousURL = lastSetImageURLByScreen[screenID]
                ?? lastSetImageURLByFingerprint[fingerprint]
            if checks[screenID]?.target.url != url { cancelCheck(screenID) }
            registrations[screenID] = DesktopPosterRegistration(
                generation: WallpaperCrossTypeTransitionCoordinator.shared.generation(for: screenID),
                fingerprint: fingerprint, url: url, videoPoster: videoPoster
            )

            cropTasks[screenID]?.cancel()
            cropGenerations[screenID] = UUID()
            if let sourceURL {
                staticSourceByFingerprint[fingerprint] = sourceURL
            } else if videoPoster != nil || previousURL?.standardizedFileURL != url.standardizedFileURL {
                staticSourceByFingerprint.removeValue(forKey: fingerprint)
            }
            lastSetImageURLByScreen[screenID] = url
            lastSetImageURLByFingerprint[fingerprint] = url
            // A later bookkeeping call often repeats the same poster with no
            // options. Preserve the concrete options from the actual desktop
            // write so a pending refresh keeps the intended fill behavior.
            if !options.isEmpty || lastOptionsByScreen[screenID] == nil {
                lastOptionsByScreen[screenID] = options
            }
            if !options.isEmpty || lastOptionsByFingerprint[fingerprint] == nil {
                lastOptionsByFingerprint[fingerprint] = options
            }

            guard previousURL?.standardizedFileURL != url.standardizedFileURL else {
                continue
            }
        }
        persistFingerprintState()

        // 静态壁纸写入会让 wallpaper agent 新增一份 24MB+ 的解码缓存，
        // 触发一次系统壁纸缓存水位检查（内部 10 秒防抖 + 10 分钟节流 + 2GB 阈值，常态零开销）
        WallpaperSystemCacheJanitor.shared.noteWallpaperChanged()
    }

    /// 返回指定屏幕最后通过 App 设置的静态壁纸 URL（无记录时返回 nil）
    func imageURL(for screen: NSScreen) -> URL? {
        let screenID = screen.wallpaperScreenIdentifier
        let fingerprint = screen.wallpaperScreenFingerprint
        if let source = WallpaperScreenIdentity.value(in: staticSourceByFingerprint, forFingerprint: fingerprint) { return source }
        return lastSetImageURLByScreen[screenID]
            ?? WallpaperScreenIdentity.value(
                in: lastSetImageURLByFingerprint,
                forFingerprint: fingerprint
            )
    }

    /// 清除静态壁纸注册（例如用户手动在系统设置里改了壁纸）
    /// - Parameter screen: 目标屏幕；nil 表示清除所有屏幕
    func clearRegistration(for screen: NSScreen? = nil) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("desktop.clear", ["screen": screen]); return }
        if let screen = screen {
            let screenID = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint
            cancelCheck(screenID)
            registrations[screenID] = nil
            lastSetImageURLByScreen.removeValue(forKey: screenID)
            lastSetImageURLByFingerprint.removeValue(forKey: fingerprint)
            staticSourceByFingerprint.removeValue(forKey: fingerprint)
            cropTasks[screenID]?.cancel()
            cropGenerations[screenID] = UUID()
            lastOptionsByScreen.removeValue(forKey: screenID)
            lastOptionsByFingerprint.removeValue(forKey: fingerprint)
        } else {
            for check in checks.values { check.task.cancel() }
            checks.removeAll()
            registrations.removeAll()
            staticSourceByFingerprint.removeAll()
            for task in cropTasks.values { task.cancel() }
            cropTasks.removeAll()
            cropGenerations.removeAll()
            lastSetImageURLByScreen.removeAll()
            lastSetImageURLByFingerprint.removeAll()
            lastOptionsByScreen.removeAll()
            lastOptionsByFingerprint.removeAll()
        }
        persistFingerprintState()
    }

    func clearRegistration(screenID: String, fingerprint: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("desktop.clearIdentity", ["id": screenID, "fingerprint": fingerprint]); return }
        cancelCheck(screenID)
        registrations[screenID] = nil
        lastSetImageURLByScreen.removeValue(forKey: screenID)
        lastSetImageURLByFingerprint.removeValue(forKey: fingerprint)
        staticSourceByFingerprint.removeValue(forKey: fingerprint)
        cropTasks[screenID]?.cancel()
        cropGenerations[screenID] = UUID()
        lastOptionsByScreen.removeValue(forKey: screenID)
        lastOptionsByFingerprint.removeValue(forKey: fingerprint)
        persistFingerprintState()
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

    /// 单个库条目或目录重命名后，同步更新内存与持久化的桌面静态壁纸路径映射。
    @MainActor
    func updateItemPath(from oldPath: String, to newPath: String) {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return }

        var fingerprintStateChanged = false
        var originalStateChanged = false

        for (screenID, url) in Array(lastSetImageURLByScreen) {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                lastSetImageURLByScreen[screenID] = updated
            }
        }
        for (fingerprint, url) in Array(lastSetImageURLByFingerprint) {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                lastSetImageURLByFingerprint[fingerprint] = updated
                fingerprintStateChanged = true
            }
        }
        for (fingerprint, url) in Array(staticSourceByFingerprint) {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                staticSourceByFingerprint[fingerprint] = updated
                fingerprintStateChanged = true
            }
        }
        for (fingerprint, url) in Array(originalImageURLByFingerprint) {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                originalImageURLByFingerprint[fingerprint] = updated
                originalStateChanged = true
            }
        }
        for (screenID, registration) in Array(registrations) {
            let nextURL = Self.rewrittenFileURL(registration.url, from: oldPath, to: newPath)
            let nextPoster = registration.videoPoster.flatMap { Self.rewrittenFileURL($0, from: oldPath, to: newPath) }
            if nextURL != nil || nextPoster != nil {
                registrations[screenID] = DesktopPosterRegistration(
                    generation: registration.generation,
                    fingerprint: registration.fingerprint,
                    url: nextURL ?? registration.url,
                    videoPoster: nextPoster ?? registration.videoPoster
                )
            }
        }

        guard !BackgroundRuntimeRole.isRemoteUI else { return }

        // 兜底更新持久化存储（兼容内存未加载的键）
        if let data = WaifuXPreferences.shared.data(forKey: Self.sourceStateKey),
           var persistedSources = try? JSONDecoder().decode([String: URL].self, from: data) {
            var changed = false
            for (fp, url) in Array(persistedSources) {
                if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                    persistedSources[fp] = updated
                    if staticSourceByFingerprint[fp] == nil {
                        staticSourceByFingerprint[fp] = updated
                    }
                    changed = true
                }
            }
            if changed {
                fingerprintStateChanged = true
            }
        }

        if let str = WaifuXPreferences.shared.string(forKey: Self.fingerprintStateKey),
           let data = str.data(using: .utf8),
           var persistedFP = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            var changed = false
            for (fp, raw) in Array(persistedFP) {
                if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                    persistedFP[fp] = updated
                    if lastSetImageURLByFingerprint[fp] == nil, let url = URL(string: updated) {
                        lastSetImageURLByFingerprint[fp] = url
                    }
                    changed = true
                }
            }
            if changed {
                fingerprintStateChanged = true
            }
        }

        if let data = WaifuXPreferences.shared.data(forKey: Self.originalFingerprintStateKey),
           var persistedOrig = try? JSONDecoder().decode([String: String].self, from: data) {
            var changed = false
            for (fp, raw) in Array(persistedOrig) {
                if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                    persistedOrig[fp] = updated
                    if originalImageURLByFingerprint[fp] == nil, let url = URL(string: updated), url.isFileURL {
                        originalImageURLByFingerprint[fp] = url
                    }
                    changed = true
                }
            }
            if changed {
                originalStateChanged = true
            }
        }

        if fingerprintStateChanged {
            persistFingerprintState()
        }
        if originalStateChanged {
            persistOriginalFingerprintState()
        }
    }

    /// 竖图模糊填充开关变化后，按当前显示设置重渲染已注册的静态源；
    /// 否则开关只影响下一次设置壁纸，桌面停留在旧的派生图上。
    /// UI 进程只转发给 Helper：桌面写入与源登记都归 Helper 所有。
    func refreshStaticSourcesForBlurFillPreference() {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send("desktop.blurFillRefresh"); return
        }
        handleCropChanged(Notification(name: DisplayCropSettingsStore.cropDidChangeNotification,
                                       object: nil, userInfo: ["screenID": "*"]))
    }

    /// Only an explicitly registered static source may rewrite system wallpaper.
    /// Renderer posters never become sources for this path.
    @objc private func handleCropChanged(_ note: Notification) {
        guard BackgroundRuntimeRole.isHelper, BackgroundRuntimeRole.allowsDesktopRendering,
              VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled,
              !VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection,
              let requested = note.userInfo?["screenID"] as? String else { return }
        for screen in NSScreen.screens where requested == "*" || requested == screen.wallpaperScreenIdentifier {
            let id = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint
            guard canReplayRegistration(on: screen),
                  let source = WallpaperScreenIdentity.value(in: staticSourceByFingerprint, forFingerprint: fingerprint),
                  !VideoWallpaperManager.shared.hasActiveWallpaper(on: screen),
                  !WallpaperEngineXBridge.shared.isManaging(screen: screen),
                  !StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen]) else { continue }
            cropTasks[id]?.cancel()
            let generation = UUID()
            cropGenerations[id] = generation
            let settings = DisplayCropSettingsStore.shared.settings(for: screen)
            cropTasks[id] = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    guard let self else { return }
                    let prepared = try await StaticWallpaperApplyService.preparedSystemWallpaper(from: source, for: screen)
                    guard !Task.isCancelled, self.cropGenerations[id] == generation, self.canReplayRegistration(on: screen),
                           NSScreen.screens.contains(where: { $0.wallpaperScreenIdentifier == id }),
                          WallpaperScreenIdentity.value(in: self.staticSourceByFingerprint, forFingerprint: fingerprint) == source,
                          DisplayCropSettingsStore.shared.settings(for: screen) == settings,
                          VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled,
                          !VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection,
                          !VideoWallpaperManager.shared.hasActiveWallpaper(on: screen),
                          !WallpaperEngineXBridge.shared.isManaging(screen: screen),
                          !StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen]) else { return }
                    try NSWorkspace.shared.setDesktopImageURLForAllSpaces(prepared.url, for: screen, options: prepared.options)
                    self.registerWallpaperSet(prepared.url, for: screen, options: prepared.options, sourceURL: source)
                } catch is CancellationError {
                    // A newer layout or source owns this display.
                } catch {
                    AppLogger.error(.wallpaper, "Static wallpaper layout update failed", metadata: ["screen": id, "error": error.localizedDescription])
                }
            }
        }
    }

    /// 应用变为活跃时的备用同步入口（处理 activeSpaceDidChangeNotification 丢失的情况）
    func syncOnAppActivation() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("desktop.activation"); return }
        let screenCount = NSScreen.screens.count
        if screenCount <= 1, !requiresActivationRecoverySync {
            AppLogger.debug(.ui, "Desktop wallpaper activation sync skipped", metadata: [
                "reason": "singleDisplayNoRecoveryNeeded",
                "screenCount": screenCount
            ])
            return
        }

        pendingActivationSyncWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.performSync(source: "appActivation")
            self.requiresActivationRecoverySync = false
        }
        pendingActivationSyncWorkItem = workItem
        // 激活应用的首帧优先给 UI；桌面跨 Space 同步延后一拍，避免把窗口唤醒卡在主线程上。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: workItem)
    }

    @objc private func handleActiveSpaceChanged() {
        // 上一个 Space 的节流补跑不能抢在本次切换稳定前写入桌面。
        pendingThrottledSyncWorkItem?.cancel()
        pendingThrottledSyncWorkItem = nil
        // Debounce：快速连续切换 Space 时，取消之前的延迟任务，只保留最后一次
        pendingSyncWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.performSync(source: "spaceChange")
        }
        pendingSyncWorkItem = workItem
        // 延迟再同步，确保 Space 切换动画完全结束、系统桌面状态稳定后再执行
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    @objc private func handleScreenParametersChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.requiresActivationRecoverySync = true
            // 防抖：延迟 0.5s 执行
            self.pendingScreenChangeWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.relinkScreenStateForCurrentDisplays()
                // 显示器变化后立即同步壁纸，确保新接入/重新枚举的显示器立即获得正确的壁纸
                self.performSync(source: "screenChange")
            }
            self.pendingScreenChangeWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }
    }

    @objc private func handleSystemDidWake() {
        // 系统唤醒后延迟同步，给 macOS 时间重新枚举所有显示器
        // 注意：不 cancel pendingScreenChangeWorkItem（那是 screenParametersChanged 的专用 work item），
        // 避免 screenParametersChanged 在唤醒期间触发时把唤醒重建任务连带后续二次重试一起 cancel 掉。
        // performSync 内部有 0.5s 节流，重复请求会合并为一次尾沿同步。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.requiresActivationRecoverySync = true
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.relinkScreenStateForCurrentDisplays()
                self.performSync(source: "systemWake")
                // 二次延迟同步：外接显示器可能 1~2 秒后才被 macOS 完全枚举
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self else { return }
                    self.relinkScreenStateForCurrentDisplays()
                    self.performSync(source: "systemWakeRetry")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
        }
    }

    @objc private func handleScreensDidWake() {
        // 屏幕唤醒后延迟同步（不 cancel pendingScreenChangeWorkItem，理由同上）
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.requiresActivationRecoverySync = true
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.relinkScreenStateForCurrentDisplays()
                self.performSync(source: "screensWake")
                // 二次延迟同步：应对显示器延迟枚举
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self else { return }
                    self.relinkScreenStateForCurrentDisplays()
                    self.performSync(source: "screensWakeRetry")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
        }
    }

    private func relinkScreenStateForCurrentDisplays() {
        let currentScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))

        // 清掉已断屏的 screenID 键；fingerprint 级注册保留，供重插 / Space 同步
        let orphanScreenIDs = Set(lastSetImageURLByScreen.keys)
            .union(lastOptionsByScreen.keys)
            .subtracting(currentScreenIDs)
        for screenID in orphanScreenIDs {
            cancelCheck(screenID)
            registrations[screenID] = nil
            lastSetImageURLByScreen.removeValue(forKey: screenID)
            lastOptionsByScreen.removeValue(forKey: screenID)
        }
        if !orphanScreenIDs.isEmpty {
            print("[DesktopWallpaperSyncManager] Dropped \(orphanScreenIDs.count) orphaned screenID registration(s) after disconnect")
        }

        var relinkedCount = 0
        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint

            if lastSetImageURLByScreen[screenID] == nil,
               let url = WallpaperScreenIdentity.value(
                   in: lastSetImageURLByFingerprint,
                   forFingerprint: fingerprint
               ) {
                lastSetImageURLByScreen[screenID] = url
                relinkedCount += 1
            }
            if lastOptionsByScreen[screenID] == nil,
               let options = WallpaperScreenIdentity.value(
                   in: lastOptionsByFingerprint,
                   forFingerprint: fingerprint
               ) {
                lastOptionsByScreen[screenID] = options
            }
        }
        if relinkedCount > 0 {
            print("[DesktopWallpaperSyncManager] Relinked wallpaper registration for \(relinkedCount) reconnected screen(s)")
        }
    }

    // MARK: - 持久化（指纹维度）

    /// 查询某块外接屏（按物理指纹）是否曾由 App 设过壁纸，用于外接屏重连时抑制"显示器接入"弹窗。
    /// 校验持久化的壁纸文件仍存在于磁盘，并跳过运行时临时 capture 路径。
    func hasPersistedWallpaperForFingerprint(_ fingerprint: String) -> Bool {
        guard let url = WallpaperScreenIdentity.value(
            in: lastSetImageURLByFingerprint,
            forFingerprint: fingerprint
        ) else { return false }
        let path = url.path
        // 跳过 wallpaper-wgpu / wallpaperengine-cli 运行时 capture 路径，应用重启后不存在
        if path.contains("wallpaper-wgpu-capture") || path.contains("wallpaperengine-cli-capture") {
            return false
        }
        return FileManager.default.fileExists(atPath: path)
    }

    private func persistFingerprintState() {
        var didWritePreferences = false
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(staticSourceByFingerprint), data != lastPersistedSourceData {
            WaifuXPreferences.shared.set(data, forKey: Self.sourceStateKey)
            lastPersistedSourceData = data
            didWritePreferences = true
        }
        let fpDict = lastSetImageURLByFingerprint.mapValues { $0.absoluteString }
        if fpDict.isEmpty {
            if lastPersistedFingerprintJSON != "" {
                WaifuXPreferences.shared.removeObject(forKey: Self.fingerprintStateKey)
                lastPersistedFingerprintJSON = ""
                didWritePreferences = true
            }
        } else if let data = try? JSONSerialization.data(withJSONObject: fpDict, options: [.sortedKeys]),
                  let str = String(data: data, encoding: .utf8),
                  str != lastPersistedFingerprintJSON {
            WaifuXPreferences.shared.set(str, forKey: Self.fingerprintStateKey)
            lastPersistedFingerprintJSON = str
            didWritePreferences = true
        }
        // Static wallpaper changes have no video/overlay event when system sync
        // is enabled. Publish after updating the maps so Helper followers see it.
        if didWritePreferences {
            NotificationCenter.default.post(name: Self.registrationDidChangeNotification, object: self)
        }
    }

    private func loadFingerprintState() {
        guard let str = WaifuXPreferences.shared.string(forKey: Self.fingerprintStateKey),
              let data = str.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return
        }
        for (fingerprint, urlString) in dict {
            lastSetImageURLByFingerprint[fingerprint] = URL(string: urlString)
        }
        migrateLegacyFingerprintStateIfNeeded()
    }

    /// 旧版会把 scene 实时渲染窗口截图注册为系统壁纸。该来源已经移除，必须同时
    /// 清掉持久化注册，避免切换 Space 或唤醒时把历史截图重新写回桌面/锁屏。
    private func purgeLegacyRendererCaptureState() {
        let legacyDirectory = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Caches/com.waifux.wallpaperengine/captured-frames", isDirectory: true)
            .standardizedFileURL
        let legacyPrefix = legacyDirectory.path.hasSuffix("/")
            ? legacyDirectory.path
            : legacyDirectory.path + "/"

        let legacyFingerprints = lastSetImageURLByFingerprint.compactMap { fingerprint, url in
            url.standardizedFileURL.path.hasPrefix(legacyPrefix) ? fingerprint : nil
        }
        for fingerprint in legacyFingerprints {
            lastSetImageURLByFingerprint.removeValue(forKey: fingerprint)
            lastOptionsByFingerprint.removeValue(forKey: fingerprint)
        }

        let legacyScreenIDs = lastSetImageURLByScreen.compactMap { screenID, url in
            url.standardizedFileURL.path.hasPrefix(legacyPrefix) ? screenID : nil
        }
        for screenID in legacyScreenIDs {
            lastSetImageURLByScreen.removeValue(forKey: screenID)
            lastOptionsByScreen.removeValue(forKey: screenID)
        }

        for key in WaifuXPreferences.shared.dictionaryRepresentation().keys where key.hasPrefix("cached_frame_") {
            WaifuXPreferences.shared.removeObject(forKey: key)
        }
        try? FileManager.default.removeItem(at: legacyDirectory)

        if !legacyFingerprints.isEmpty || !legacyScreenIDs.isEmpty {
            persistFingerprintState()
            print("[DesktopWallpaperSyncManager] 已清除旧 scene 窗口截图壁纸注册")
        }
    }

    /// 旧版无序列号指纹无法可靠地区分同型号显示器。升级时从 macOS 当前每屏
    /// 桌面读取实际壁纸重建新版状态，不能复用旧字典中的单个 URL。
    private func migrateLegacyFingerprintStateIfNeeded() {
        let screensByLegacyFingerprint = Dictionary(grouping: NSScreen.screens, by: \.legacyWallpaperScreenFingerprint)
        var didChange = false

        for (legacyFingerprint, screens) in screensByLegacyFingerprint {
            guard lastSetImageURLByFingerprint[legacyFingerprint] != nil,
                  let firstScreen = screens.first,
                  firstScreen.wallpaperScreenFingerprint != legacyFingerprint else {
                continue
            }

            lastSetImageURLByFingerprint.removeValue(forKey: legacyFingerprint)
            didChange = true

            for screen in screens {
                guard let currentURL = NSWorkspace.shared.desktopImageURL(for: screen) else {
                    continue
                }
                lastSetImageURLByFingerprint[screen.wallpaperScreenFingerprint] = currentURL
            }
        }

        if didChange {
            persistFingerprintState()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// 执行实际同步逻辑
    private func performSync(source: String) {
        let start = Date()
        pendingThrottledSyncWorkItem?.cancel()
        pendingThrottledSyncWorkItem = nil
        // 保留写入频率限制，但不能直接丢弃最后一次 Space/唤醒/显示器同步。
        // 补跑只捕获触发来源；执行时重新读取每屏最新静图或 video/scene/web poster。
        if let last = lastSyncTime {
            let remainingInterval = minimumSyncInterval - start.timeIntervalSince(last)
            if remainingInterval > 0 {
                let workItem = DispatchWorkItem { [weak self] in
                    self?.performSync(source: source)
                }
                pendingThrottledSyncWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + remainingInterval, execute: workItem)
                print("[DesktopWallpaperSyncManager] Deferring sync from '\(source)' (throttled)")
                return
            }
        }
        lastSyncTime = start

        let videoManager = VideoWallpaperManager.shared
        let hasStaticRegistrations = !lastSetImageURLByScreen.isEmpty || !lastSetImageURLByFingerprint.isEmpty
        let hasDynamicWallpaper = videoManager.isVideoWallpaperActive
        guard hasStaticRegistrations || hasDynamicWallpaper else {
            AppLogger.debug(.ui, "Desktop wallpaper sync skipped", metadata: [
                "source": source,
                "reason": "noRegisteredWallpaperState"
            ])
            return
        }

        let workspace = NSWorkspace.shared
        let currentScreens = NSScreen.screens
        relinkScreenStateForCurrentDisplays()
        let shouldSkipStaticDesktopWrites: Bool = {
            if #available(macOS 26.0, *) {
                return videoManager.shouldPreserveLockScreenWallpaperSelection
            }
            return false
        }()
        var syncWrites = 0

        // 1. 对每个当前屏幕，优先同步该屏幕自己的壁纸状态
        for screen in currentScreens {
            let screenID = screen.wallpaperScreenIdentifier
            let fingerprint = screen.wallpaperScreenFingerprint

            // 系统壁纸同步关闭时跳过本屏的同步，避免后续 Space 切换回写系统壁纸。
            guard videoManager.isSystemWallpaperSyncEnabled else {
                print("[DesktopWallpaperSyncManager] [\(source)] 🧊 系统壁纸同步已关闭，跳过同步 for screen \(screen.localizedName)")
                continue
            }

            // 全屏 / 分屏 / 系统 Space（type != 0）禁止写系统壁纸，避免永久写入临时 Space UUID。
            guard Self.allowsCurrentSpaceWrite(for: screen) else {
                cancelCheck(screenID)
                continue
            }
            // 被动同步（切空间 / 多屏激活）绝不广播全空间，且当前桌面已匹配时直接跳过，
            // 避免多屏切回 WaifuX 时反复触发 WallpaperImageExtension 重载与读回超时循环。
            let isPassiveSync = (source == "spaceChange" || source == "appActivation")
            let preferAllSpaces = !isPassiveSync

            guard canReplayRegistration(on: screen) else { continue }
            // 切 Space 的延迟同步不能抢走首帧屏障正在等的同一笔写入。
            if let check = checks[screenID], check.pending, !check.task.isCancelled,
               let registration = registrations[screenID], check.target.url == registration.url,
               check.target.matches(generation: registration.generation, fingerprint: fingerprint) { continue }
            if videoManager.hasActiveWallpaper(on: screen), videoManager.isVideoWallpaperActive {
                guard let posterURL = registrations[screenID]?.videoCandidate(for: videoManager.posterURL(for: screen)) else {
                    // 无封面不能掉到下面的旧静图分支。
                    continue
                }
                // ⚠️ 动态锁屏启用时跳过 poster 同步，避免触发 setDesktopImageURL 导致系统重置扩展选择
                if shouldSkipStaticDesktopWrites {
                    print("[DesktopWallpaperSyncManager] [\(source)] 🔒 动态锁屏已启用，跳过 poster 同步 for screen \(screen.localizedName)")
                } else if isPassiveSync,
                          Self.desktopPathsMatch(workspace.desktopImageURL(for: screen), posterURL) {
                    // 当前 Space 已与目标底图一致，避免切 Space / 多屏激活重复写入。
                } else {
                    do {
                        let writeStart = Date()
                        // 使用 "充满屏幕" 缩放模式，与初始设置保持一致
                        let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
                            .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
                            .allowClipping: true
                        ]
                        try workspace.setDesktopImageURLForAllSpaces(
                            posterURL, for: screen, options: fillOptions, preferAllSpaces: preferAllSpaces
                        )
                        syncWrites += 1
                        let elapsedMS = Date().timeIntervalSince(writeStart) * 1000
                        if elapsedMS >= 250 {
                            AppLogger.warn(.ui, "Desktop wallpaper sync write was slow", metadata: [
                                "source": source,
                                "screen": screen.localizedName,
                                "kind": "videoPoster",
                                "durationMS": String(format: "%.0f", elapsedMS)
                            ])
                        }
                        print("[DesktopWallpaperSyncManager] [\(source)] Synced video poster for screen \(screen.localizedName)")
                    } catch {
                        AppLogger.error(.wallpaper, "Desktop wallpaper sync failed", metadata: [
                            "source": source,
                            "screen": screen.localizedName,
                            "kind": "videoPoster",
                            "url": posterURL.lastPathComponent,
                            "error": error.localizedDescription
                        ])
                        print("[DesktopWallpaperSyncManager] [\(source)] Failed to sync poster for screen \(screen.localizedName): \(error)")
                    }
                }
                continue
            }

            // 否则同步该屏幕最后注册的静态壁纸。若有独立原图登记，必须从原图
            // 按当前显示模式重新生成派生图，不能把旧 DisplayLayouts 结果直接回写。
            guard let registeredURL = lastSetImageURLByScreen[screenID]
                    ?? WallpaperScreenIdentity.value(
                        in: lastSetImageURLByFingerprint,
                        forFingerprint: fingerprint
                    ) else {
                continue
            }
            if let sourceURL = WallpaperScreenIdentity.value(in: staticSourceByFingerprint, forFingerprint: fingerprint) {
                if isPassiveSync,
                   Self.desktopPathsMatch(workspace.desktopImageURL(for: screen), registeredURL) {
                    continue
                }
                let expectedSettings = DisplayCropSettingsStore.shared.settings(for: screen)
                cropTasks[screenID]?.cancel()
                let generation = UUID()
                cropGenerations[screenID] = generation
                cropTasks[screenID] = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.cropGenerations[screenID] == generation {
                            self.cropTasks.removeValue(forKey: screenID)
                        }
                    }
                    guard !Task.isCancelled, self.canReplayRegistration(on: screen),
                          self.cropGenerations[screenID] == generation,
                          self.staticSourceByFingerprint[fingerprint] == sourceURL,
                          NSScreen.screens.contains(where: { $0.wallpaperScreenIdentifier == screenID }),
                          VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled,
                          !VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection,
                          Self.allowsCurrentSpaceWrite(for: screen),
                          !VideoWallpaperManager.shared.hasActiveWallpaper(on: screen),
                          !WallpaperEngineXBridge.shared.isManaging(screen: screen),
                          !StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen]) else { return }
                    do {
                        let prepared = try await StaticWallpaperApplyService.preparedSystemWallpaper(from: sourceURL, for: screen)
                        guard !Task.isCancelled, self.canReplayRegistration(on: screen),
                              self.cropGenerations[screenID] == generation,
                              self.staticSourceByFingerprint[fingerprint] == sourceURL,
                              NSScreen.screens.contains(where: { $0.wallpaperScreenIdentifier == screenID }),
                              DisplayCropSettingsStore.shared.settings(for: screen) == expectedSettings,
                              VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled,
                              !VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection,
                              Self.allowsCurrentSpaceWrite(for: screen),
                              !VideoWallpaperManager.shared.hasActiveWallpaper(on: screen),
                              !WallpaperEngineXBridge.shared.isManaging(screen: screen),
                              !StaticImageWallpaperOverlayManager.shared.hasActiveWallpaper(on: [screen]) else { return }
                        if isPassiveSync,
                           Self.desktopPathsMatch(NSWorkspace.shared.desktopImageURL(for: screen), prepared.url) {
                            return
                        }
                        try NSWorkspace.shared.setDesktopImageURLForAllSpaces(
                            prepared.url, for: screen, options: prepared.options,
                            preferAllSpaces: preferAllSpaces
                        )
                        self.registerWallpaperSet(prepared.url, for: screen, options: prepared.options, sourceURL: sourceURL)
                    } catch is CancellationError {
                    } catch {
                        AppLogger.error(.wallpaper, "Static wallpaper re-prepare during sync failed", metadata: [
                            "screen": screen.localizedName, "error": error.localizedDescription
                        ])
                    }
                }
                continue
            }
            let url = registeredURL

            // 跳过 wallpaper-wgpu 渲染的临时 capture 路径（应用重启后不存在）
            if url.path.contains("wallpaper-wgpu-capture") || url.path.contains("wallpaperengine-cli-capture") {
                print("[DesktopWallpaperSyncManager] [\(source)] Skipping wallpaper-wgpu capture path for screen \(screen.localizedName)")
                continue
            }

            if shouldSkipStaticDesktopWrites {
                print("[DesktopWallpaperSyncManager] [\(source)] 🔒 动态锁屏已启用，跳过静态壁纸同步 for screen \(screen.localizedName)")
                continue
            }

            guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
                continue
            }

            if isPassiveSync,
               Self.desktopPathsMatch(workspace.desktopImageURL(for: screen), url) {
                continue
            }

            do {
                let writeStart = Date()
                // 使用 setDesktopImageURLForAllSpaces 确保所有 Spaces 同步，
                // 该方法内部已发送 com.apple.desktop 通知，无需额外触发
                let options = lastOptionsByScreen[screenID]
                    ?? WallpaperScreenIdentity.value(
                        in: lastOptionsByFingerprint,
                        forFingerprint: fingerprint
                    )
                    ?? (url.pathComponents.contains("DisplayLayouts") ? [
                        .imageScaling: NSNumber(value: NSImageScaling.scaleAxesIndependently.rawValue), .allowClipping: false] : [:])
                try workspace.setDesktopImageURLForAllSpaces(
                    url, for: screen, options: options, preferAllSpaces: preferAllSpaces
                )
                syncWrites += 1
                let elapsedMS = Date().timeIntervalSince(writeStart) * 1000
                if elapsedMS >= 250 {
                    AppLogger.warn(.ui, "Desktop wallpaper sync write was slow", metadata: [
                        "source": source,
                        "screen": screen.localizedName,
                        "kind": "staticWallpaper",
                        "durationMS": String(format: "%.0f", elapsedMS)
                    ])
                }
                print("[DesktopWallpaperSyncManager] [\(source)] Synced static wallpaper for screen \(screen.localizedName)")
            } catch {
                AppLogger.error(.wallpaper, "Desktop wallpaper sync failed", metadata: [
                    "source": source,
                    "screen": screen.localizedName,
                    "kind": "staticWallpaper",
                    "url": url.lastPathComponent,
                    "error": error.localizedDescription
                ])
                print("[DesktopWallpaperSyncManager] [\(source)] Failed to sync wallpaper for screen \(screen.localizedName): \(error)")
            }
        }

        let totalMS = Date().timeIntervalSince(start) * 1000
        let logMetadata: [String: Any] = [
            "source": source,
            "screens": currentScreens.count,
            "writes": syncWrites,
            "durationMS": String(format: "%.0f", totalMS),
            "skipStaticWrites": shouldSkipStaticDesktopWrites
        ]
        if totalMS >= 500 {
            AppLogger.warn(.ui, "Desktop wallpaper sync completed slowly", metadata: logMetadata)
        } else {
            AppLogger.debug(.ui, "Desktop wallpaper sync completed", metadata: logMetadata)
        }
    }

    private static func desktopPathsMatch(_ current: URL?, _ expected: URL) -> Bool {
        guard let current else { return false }
        return current.resolvingSymlinksInPath().standardizedFileURL.path
            == expected.resolvingSymlinksInPath().standardizedFileURL.path
    }

}
