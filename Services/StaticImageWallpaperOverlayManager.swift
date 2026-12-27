import AppKit
import Combine
import CoreImage
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// 静态壁纸独立显示 Overlay 管理器
///
/// 当「系统壁纸同步」关闭时，静态壁纸不再走 `setDesktopImageURL`，
/// 改由本管理器在 desktop 级 NSWindow 上用 NSImageView 直接覆盖桌面显示，
/// 与视频/场景/web 动态壁纸引擎各自独立、互不干扰。
///
/// 窗口层级与 `VideoWallpaperManager` 的视频壁纸窗口一致（`CGWindowLevelForKey(.desktopWindow)`），
/// 低于颗粒蒙层（`+1`）与时钟 overlay（`+20`），叠加顺序天然正确。
///
/// 裁切逻辑与视频壁纸完全一致：使用 `CropLayoutEngine` 计算 viewport + wallpaperCropRect，
/// 通过 CALayer frame + mask 实现 pan/zoom/letterbox。
/// layer 结构与 `WallpaperVideoContainerView` 完全对齐：override backing layer + masksToBounds 容器。
///
/// 持久化：每屏静态图 URL 写入 UserDefaults（`static_image_overlay_state_v1`），
/// App 启动时 `restoreIfNeeded()` 在 sync 关闭且无活跃动态壁纸时自动重建 overlay。
@MainActor
final class StaticImageWallpaperOverlayManager {
    static let shared = StaticImageWallpaperOverlayManager()

    /// 每个屏幕的静态图 overlay 窗口（key 为 screenID）
    private var imageWindows: [String: NSWindow] = [:]
    private var isImmersionModeActive: Bool = false

    func hasActiveImageWindow(for screenID: String) -> Bool {
        imageWindows[screenID] != nil
    }

    func setImmersionMode(_ enabled: Bool) {
        isImmersionModeActive = enabled
        let targetLevel: NSWindow.Level = enabled
            ? ImmersionModeManager.wallpaperWindowLevel
            : .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        for window in imageWindows.values {
            window.level = targetLevel
            window.orderFrontRegardless()
        }
    }
    private var remoteActiveScreens = Set<String>()
    private var isTerminating = false

    /// 每个屏幕当前显示的图片 URL（内存镜像，供 refreshWindows 重建使用）
    private var imageByScreen: [String: URL] = [:]
    /// 按物理显示器指纹索引的静态图 URL，用于外接屏重插后 screenID 变化时恢复。
    private var imageByScreenFingerprint: [String: URL] = [:]

    /// 状态变化信号，供外部 Combine 订阅（每次 show/hide/clear 时递增）
    @Published private(set) var stateChangeSignal: Int = 0

    /// 每个屏幕的图片原始像素尺寸（用于 CropLayoutEngine 计算）
    private var imageSizes: [String: CGSize] = [:]
    /// 每屏静态图源文件自带黑边的内容裁切框。只在全屏自动铺满模式下叠加。
    private var imageLetterboxContentCrops: [String: UnitRect] = [:]
    private var imageLetterboxAnalysisTasks: [String: Task<UnitRect?, Never>] = [:]
    private var presentationRequests: [String: UUID] = [:]
    private var imageLetterboxAnalysisTokens: [String: UUID] = [:]
    private var imageLetterboxCropCache: [String: UnitRect] = [:]
    /// `refreshWindows()` 的日志去重状态。该方法由屏幕参数变化/Space 切换/唤醒
    /// 三条路径调用，通知风暴下会每秒被触发数十次，而绝大多数调用前后屏幕集合
    /// 与已挂载窗口完全相同——那些调用只需执行，不需要各写一条 ERROR。
    private var lastLoggedRefreshSignature: String?
    private var lastLoggedRefreshAt = Date.distantPast
    private var imageLetterboxNoCropCache = Set<String>()

    private var cancellables = Set<AnyCancellable>()

    /// 持久化键：`{screenID: imageURLString}` JSON
    private static let stateKey = "static_image_overlay_state_v1"
    private static let fingerprintStateKey = "static_image_overlay_fingerprint_state_v1"

    private init() {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.observe { [weak self] snapshot in
                guard let self, let values = snapshot["staticOverlay"] as? [String: Any] else { return }
                imageByScreen = (values["screens"] as? [String: String] ?? [:]).compactMapValues(URL.init(string:))
                imageByScreenFingerprint = (values["fingerprints"] as? [String: String] ?? [:]).compactMapValues(URL.init(string:))
                imageSizes = (values["sizes"] as? [String: [Double]] ?? [:]).compactMapValues { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
                remoteActiveScreens = Set(values["active"] as? [String] ?? [])
                stateChangeSignal &+= 1
            }
            return
        }
        // Space 切换后重新显示 overlay（desktop 级窗口可能被系统重排）
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )

        // 屏幕配置变化（外接显示器插拔）
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // 系统唤醒后刷新
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        // crop 配置变化时实时刷新（与视频壁纸行为一致）
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCropDidChange),
            name: DisplayCropSettingsStore.cropDidChangeNotification,
            object: nil
        )
    }

    func backgroundSnapshot() -> [String: Any] {
        ["screens": imageByScreen.mapValues(\.absoluteString), "fingerprints": imageByScreenFingerprint.mapValues(\.absoluteString), "sizes": imageSizes.mapValues { [$0.width, $0.height] }, "active": Array(imageWindows.keys)]
    }

    // MARK: - 显示 / 隐藏

    /// 为所有屏幕显示同一张静态图，并持久化状态。
    func showAll(imageURL: URL) {
        guard BackgroundRuntimeRole.isHelper else { return }
        let requests = NSScreen.screens.map { ($0, beginPresentation(for: $0)) }
        Task { @MainActor in
            for (screen, token) in requests {
                await showPrepared(imageURL: imageURL, for: screen, token: token)
            }
        }
    }

    /// 为所有屏幕显示同一张静态图：先完成黑边分析，再真正更新 overlay。
    func showAllPrepared(imageURL: URL) async {
        guard BackgroundRuntimeRole.isHelper else { return }

        let requests = NSScreen.screens.map { ($0, beginPresentation(for: $0)) }
        for (screen, token) in requests {
            await showPrepared(imageURL: imageURL, for: screen, token: token)
        }
        persistState()
    }

    /// 为指定屏幕显示静态图（覆盖已有窗口），并持久化状态。
    func show(imageURL: URL, for screen: NSScreen) {
        guard BackgroundRuntimeRole.isHelper else { return }
        let token = beginPresentation(for: screen)
        Task { @MainActor in
            await showPrepared(imageURL: imageURL, for: screen, token: token)
        }
    }

    /// 为指定屏幕显示静态图：先完成黑边分析，再真正更新 overlay。
    func showPrepared(imageURL: URL, for screen: NSScreen, isCurrent: @escaping @MainActor () -> Bool = { true }) async {
        guard BackgroundRuntimeRole.isHelper, isCurrent() else { return }
        await showPrepared(imageURL: imageURL, for: screen, token: beginPresentation(for: screen), isCurrent: isCurrent)
    }

    private func beginPresentation(for screen: NSScreen) -> UUID {
        let screenID = screen.wallpaperScreenIdentifier
        invalidatePresentation(for: screenID)
        let token = UUID()
        presentationRequests[screenID] = token
        return token
    }

    private func invalidatePresentation(for screenID: String) {
        presentationRequests.removeValue(forKey: screenID)
        imageLetterboxAnalysisTokens.removeValue(forKey: screenID)
        imageLetterboxAnalysisTasks.removeValue(forKey: screenID)?.cancel()
    }

    private func showPrepared(imageURL: URL, for screen: NSScreen, token: UUID, isCurrent: @escaping @MainActor () -> Bool = { true }) async {
        let screenID = screen.wallpaperScreenIdentifier
        guard !isTerminating, !Task.isCancelled, isCurrent(), presentationRequests[screenID] == token else { return }
        let settings = DisplayCropSettingsStore.shared.settings(for: screen)
        let effective = settings.isEnabled ? settings : .defaultSettings
        let usesOriginalSource = effective.displayMode != .fill
            || effective.aspectPreset != .autoFill
            || abs(effective.zoom - 1) > 0.000001
            || effective.pan != CGPoint(x: 0.5, y: 0.5)
        let imageURL = usesOriginalSource
            ? await StaticWallpaperApplyService.originalStaticSourceURL(for: imageURL)
            : imageURL
        guard !isTerminating, !Task.isCancelled, isCurrent(), presentationRequests[screenID] == token else { return }

        guard FileManager.default.fileExists(atPath: imageURL.path) else {
            print("[StaticImageOverlay] ⚠️ 图片不存在，跳过 overlay 显示: \(imageURL.path)")
            return
        }
        let screenFingerprint = screen.wallpaperScreenFingerprint
        guard Self.currentScreenExists(screenID: screenID, fingerprint: screenFingerprint) else {
            AppLogger.error(.wallpaper, "Static overlay skipped because screen disconnected before prepare", metadata: [
                "screenID": screenID,
                "fingerprint": screenFingerprint,
                "image": imageURL.lastPathComponent,
                "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
            ])
            print("[StaticImageOverlay] ⚠️ 屏幕已断开，跳过 overlay 显示: \(screen.localizedName)")
            return
        }
        imageLetterboxAnalysisTasks[screenID]?.cancel()
        imageLetterboxAnalysisTasks.removeValue(forKey: screenID)

        // Stage metadata locally. A cancelled preparation must not replace the
        // visible overlay's source map or its persisted state before commit.
        guard let img = NSImage(contentsOf: imageURL), img.size.width > 0, img.size.height > 0 else { return }
        let preparedSize: CGSize
        if let rep = img.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            preparedSize = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        } else {
            preparedSize = img.size
        }

        let contentCrop = await imageLetterboxCropIfNeeded(screenID: screenID, imageURL: imageURL)
        // hide/clear or even A -> B -> A supersedes this request. A URL check
        // alone cannot stop an older analysis from resurrecting an overlay.
        guard !isTerminating, !Task.isCancelled, isCurrent(), presentationRequests[screenID] == token else { return }
        guard Self.currentScreenExists(screenID: screenID, fingerprint: screenFingerprint) else {
            imageLetterboxContentCrops.removeValue(forKey: screenID)
            imageLetterboxAnalysisTasks.removeValue(forKey: screenID)
            AppLogger.error(.wallpaper, "Static overlay skipped because screen disconnected after letterbox analysis", metadata: [
                "screenID": screenID,
                "fingerprint": screenFingerprint,
                "image": imageURL.lastPathComponent,
                "currentScreens": NSScreen.screens.map(\.wallpaperScreenIdentifier).joined(separator: ",")
            ])
            print("[StaticImageOverlay] ⚠️ 黑边分析完成时屏幕已断开，跳过 overlay 更新: \(screen.localizedName)")
            return
        }
        imageByScreen[screenID] = imageURL
        imageByScreenFingerprint[screenFingerprint] = imageURL
        imageSizes[screenID] = preparedSize
        if let contentCrop {
            imageLetterboxContentCrops[screenID] = contentCrop
        } else {
            imageLetterboxContentCrops.removeValue(forKey: screenID)
        }

        if let existing = imageWindows[screenID] {
            // 复用窗口，只更新图片
            updateContentView(of: existing, imageURL: imageURL, screenID: screenID, screen: screen)
            // 菜单栏/非 key 时 orderFront 可能推迟合帧，表现为要点一下其它 App 才更新。
            existing.orderFrontRegardless()
            existing.displayIfNeeded()
            CATransaction.flush()
        } else {
            createWindow(for: screen, imageURL: imageURL)
        }
        persistState()
        stateChangeSignal &+= 1
    }

    /// 隐藏指定屏幕的 overlay（保留持久化记录，供下次 restoreIfNeeded 恢复）。
    func hide(for screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("overlay.hideScreen", ["screen": screen]); return }

        let screenID = screen.wallpaperScreenIdentifier
        invalidatePresentation(for: screenID)
        if let window = imageWindows.removeValue(forKey: screenID) {
            window.orderOut(nil)
            window.contentView = nil
        }
        stateChangeSignal &+= 1
    }

    /// 隐藏所有屏幕的 overlay（保留持久化记录）。
    func hideAll() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("overlay.hide", [:]); return }
        for screenID in Array(presentationRequests.keys) { invalidatePresentation(for: screenID) }
        for (_, window) in imageWindows {
            window.orderOut(nil)
            window.contentView = nil
        }
        imageWindows.removeAll()
        stateChangeSignal &+= 1
    }

    func prepareForProcessTermination() {
        guard BackgroundRuntimeRole.isHelper else { return }
        isTerminating = true
        hideAll()
    }

    /// 彻底清除持久化状态（切到视频/场景/web 或系统壁纸时调用）。
    func clearState() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("overlay.clear", [:]); return }

        imageByScreen.removeAll()
        imageByScreenFingerprint.removeAll()
        imageSizes.removeAll()
        imageLetterboxContentCrops.removeAll()
        for task in imageLetterboxAnalysisTasks.values { task.cancel() }
        imageLetterboxAnalysisTasks.removeAll()
        hideAll()
        WaifuXPreferences.shared.removeObject(forKey: Self.stateKey)
        WaifuXPreferences.shared.removeObject(forKey: Self.fingerprintStateKey)
        stateChangeSignal &+= 1
    }

    /// 彻底清除指定屏幕的静态壁纸状态，不影响其它显示器。
    func clearState(for screen: NSScreen) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("overlay.clearScreen", ["screen": screen]); return }

        let screenID = screen.wallpaperScreenIdentifier
        let fingerprint = screen.wallpaperScreenFingerprint
        imageByScreen.removeValue(forKey: screenID)
        imageByScreenFingerprint.removeValue(forKey: fingerprint)
        imageSizes.removeValue(forKey: screenID)
        imageLetterboxContentCrops.removeValue(forKey: screenID)
        imageLetterboxAnalysisTasks.removeValue(forKey: screenID)?.cancel()
        hide(for: screen)
        persistState()
        stateChangeSignal &+= 1
    }

    /// 返回指定屏幕当前显示的静态图 URL（无 overlay 时返回 nil）
    func imageURL(for screen: NSScreen) -> URL? {
        let screenID = screen.wallpaperScreenIdentifier
        let fingerprint = screen.wallpaperScreenFingerprint
        return imageByScreen[screenID] ?? imageByScreenFingerprint[fingerprint]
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

    private static func rewrittenLetterboxCacheKey(_ key: String, from oldPath: String, to newPath: String) -> String? {
        if let pipeIndex = key.firstIndex(of: "|") {
            let pathPart = String(key[..<pipeIndex])
            guard let updated = WorkshopPathIdentity.replacingPathPrefix(pathPart, from: oldPath, to: newPath) else {
                return nil
            }
            return updated + String(key[pipeIndex...])
        }
        return rewrittenURLString(key, from: oldPath, to: newPath)
    }

    /// 单个库条目或目录重命名后，更新静态 overlay 的内存/持久化路径，并重定位竖图模糊填充派生缓存。
    @MainActor
    func updateItemPath(from oldPath: String, to newPath: String) {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return }

        var memoryChanged = false
        for (screenID, url) in Array(imageByScreen) {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                imageByScreen[screenID] = updated
                memoryChanged = true
            }
        }
        for (fingerprint, url) in Array(imageByScreenFingerprint) {
            if let updated = Self.rewrittenFileURL(url, from: oldPath, to: newPath) {
                imageByScreenFingerprint[fingerprint] = updated
                memoryChanged = true
            }
        }

        let cropMatches = imageLetterboxCropCache.keys.compactMap { key -> (String, String)? in
            guard let updated = Self.rewrittenLetterboxCacheKey(key, from: oldPath, to: newPath) else {
                return nil
            }
            return (key, updated)
        }
        for (oldKey, newKey) in cropMatches {
            if let crop = imageLetterboxCropCache.removeValue(forKey: oldKey) {
                imageLetterboxCropCache[newKey] = crop
            }
        }
        let noCropMatches = imageLetterboxNoCropCache.compactMap { key -> (String, String)? in
            guard let updated = Self.rewrittenLetterboxCacheKey(key, from: oldPath, to: newPath) else {
                return nil
            }
            return (key, updated)
        }
        for (oldKey, newKey) in noCropMatches {
            imageLetterboxNoCropCache.remove(oldKey)
            imageLetterboxNoCropCache.insert(newKey)
        }

        if !BackgroundRuntimeRole.isRemoteUI {
            // 直接更新持久化记录（覆盖内存未加载的离线屏条目）
            if var saved = loadState() {
                var changed = false
                for (k, raw) in Array(saved) {
                    if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                        saved[k] = updated
                        changed = true
                    }
                }
                if changed,
                   let data = try? JSONSerialization.data(withJSONObject: saved),
                   let str = String(data: data, encoding: .utf8) {
                    WaifuXPreferences.shared.set(str, forKey: Self.stateKey)
                }
            }
            if var savedFP = loadFingerprintState() {
                var changed = false
                for (k, raw) in Array(savedFP) {
                    if let updated = Self.rewrittenURLString(raw, from: oldPath, to: newPath) {
                        savedFP[k] = updated
                        changed = true
                    }
                }
                if changed,
                   let data = try? JSONSerialization.data(withJSONObject: savedFP),
                   let str = String(data: data, encoding: .utf8) {
                    WaifuXPreferences.shared.set(str, forKey: Self.fingerprintStateKey)
                }
            }
            if memoryChanged {
                persistState()
            }
        }

        if memoryChanged {
            stateChangeSignal &+= 1
        }

        // 重定位竖图模糊填充的派生图映射，确保后续命中缓存以及删除原图时能精确清理
        let derivedDirectory = DownloadPathManager.shared.derivedWallpapersFolderURL
        Task {
            await PortraitBlurFillWallpaperService.shared.rebaseItemArtifacts(
                from: oldPath,
                to: newPath,
                derivedWallpapersDirectory: derivedDirectory
            )
        }
    }

    func hasActiveWallpaper(on screens: [NSScreen]) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return screens.contains { remoteActiveScreens.contains($0.wallpaperScreenIdentifier) } }
        return screens.contains { screen in
            imageWindows[screen.wallpaperScreenIdentifier] != nil
        }
    }

    /// 该屏当前是否存在 overlay 窗口（渲染器健康巡检判断残留遮挡用）。
    func hasOverlayWindow(for screen: NSScreen) -> Bool {
        if BackgroundRuntimeRole.isRemoteUI { return remoteActiveScreens.contains(screen.wallpaperScreenIdentifier) }
        return imageWindows[screen.wallpaperScreenIdentifier] != nil
    }

    /// 动态目标在后方加载时保持旧静态图可见，避免新 renderer 的未稳定首帧抢到前方。
    func keepPresentationFront(on screens: [NSScreen]) {
        guard BackgroundRuntimeRole.isHelper else { return }

        for screen in screens {
            guard let window = imageWindows[screen.wallpaperScreenIdentifier] else { continue }
            window.orderFrontRegardless()
            window.displayIfNeeded()
        }
        CATransaction.flush()
    }

    /// 返回指定屏幕的静态图原始像素尺寸（供 CropAdjustOverlayController 预览使用）。
    func imageSize(for screen: NSScreen) -> CGSize? {
        imageSizes[screen.wallpaperScreenIdentifier]
    }

    // MARK: - 启动恢复

    /// 扩展正在原生渲染该屏桌面时，overlay 不得出现（会冻结 mac27 菜单栏采样、
    /// 挡住系统设置切壁纸）。动态锁屏开启 + 该屏有活跃扩展管线或扩展已报告活跃 → true。
    private func extensionOwnsDesktop(_ screen: NSScreen) -> Bool {
        guard VideoWallpaperManager.shared.isLockScreenEnabled else { return false }
        guard let displayID = (screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? NSNumber)?.uint32Value else { return false }
        return WallpaperExtensionSocketServer.shared.hasActivePipeline(for: displayID)
            || VideoWallpaperManager.shared.isLockScreenExtensionActive
    }

    /// 扩展恢复活跃后调用：仅当「系统壁纸同步开启」且当前屏没有活跃动态壁纸、
    /// 且扩展已对指定显示器恢复渲染时，安全撤掉之前因扩展失活而挂起的静态图兜底 overlay，
    /// 让底层扩展接管桌面并恢复系统菜单栏采样。
    func retireFallbackOverlaysForActiveExtension(displayIDs: Set<UInt32>) {
        guard BackgroundRuntimeRole.isHelper, !displayIDs.isEmpty else { return }
        // 早退：尚未挂载任何兜底 overlay 时直接返回，避免在 VideoWallpaperManager.shared
        // 或 WallpaperEngineXBridge.shared 尚处于 dispatch_once 初始化期间反查单例触发递归死锁。
        guard !imageWindows.isEmpty else { return }
        guard VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled,
              !VideoWallpaperManager.shared.isScreenLocked,
              VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection else {
            return
        }
        for screen in NSScreen.screens {
            guard let displayID = (screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber)?.uint32Value,
                  displayIDs.contains(displayID),
                  hasOverlayWindow(for: screen),
                  !Self.isDynamicWallpaperLive(on: screen) else {
                continue
            }
            AppLogger.info(.wallpaper, "扩展已恢复活跃，撤掉静态图兜底 overlay", metadata: [
                "screenID": screen.wallpaperScreenIdentifier,
                "displayID": displayID
            ])
            clearState(for: screen)
        }
    }

    /// App 启动时调用：允许使用静态图 overlay（系统壁纸同步关闭，或动态锁屏已选但扩展未活跃）
    /// 且无活跃动态壁纸时，从持久化状态重建 overlay。
    func restoreIfNeeded() {
        guard BackgroundRuntimeRole.isHelper else { return }

        let allowFallbackForInactiveExtension = VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection
            && !VideoWallpaperManager.shared.isLockScreenExtensionActive
        // 系统壁纸同步开启且不需要给失活扩展兜底 → 走系统壁纸/扩展，不需要 overlay
        guard !VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled
                || allowFallbackForInactiveExtension else {
            return
        }
        guard let saved = loadState(), !saved.isEmpty else {
            restoreCurrentScreensFromFingerprintStateIfNeeded()
            return
        }

        // 按当前屏幕匹配已保存的图片 URL；匹配不到（屏幕已拔）的记录跳过。
        let currentScreens = NSScreen.screens
        let savedByFingerprint = loadFingerprintState() ?? [:]
        var restored = 0
        for screen in currentScreens {
            // 扩展已原生渲染该屏，或该屏已有/即将恢复动态壁纸 → 不重建 overlay
            if extensionOwnsDesktop(screen) { continue }
            if VideoWallpaperManager.shared.hasActiveWallpaper(on: screen) { continue }
            if WallpaperEngineXBridge.shared.isManaging(screen: screen)
                || WallpaperEngineXBridge.shared.hasPersistedRestoreState(for: screen) {
                continue
            }
            let screenID = screen.wallpaperScreenIdentifier
            let urlString = saved[screenID]
                ?? WallpaperScreenIdentity.value(
                    in: savedByFingerprint,
                    forFingerprint: screen.wallpaperScreenFingerprint
                )
            guard let urlString, let url = URL(string: urlString) else { continue }
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            show(imageURL: url, for: screen)
            restored += 1
        }
        if restored > 0 {
            print("[StaticImageOverlay] ✅ 启动恢复 \(restored) 屏静态图 overlay")
        }
    }

    @discardableResult
    func restorePreviousImageIfAvailable(for screen: NSScreen) -> Bool {
        guard BackgroundRuntimeRole.isHelper else { return false }
        guard !extensionOwnsDesktop(screen) else { return false }
        let allowFallbackForInactiveExtension = VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection
            && !VideoWallpaperManager.shared.isLockScreenExtensionActive
        guard !VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled
                || allowFallbackForInactiveExtension else { return false }
        guard !VideoWallpaperManager.shared.hasActiveWallpaper(on: screen) else { return false }
        guard !WallpaperEngineXBridge.shared.isManaging(screen: screen),
              !WallpaperEngineXBridge.shared.hasPersistedRestoreState(for: screen) else {
            return false
        }

        let screenID = screen.wallpaperScreenIdentifier
        let fingerprint = screen.wallpaperScreenFingerprint
        let url = imageByScreen[screenID]
            ?? WallpaperScreenIdentity.value(
                in: imageByScreenFingerprint,
                forFingerprint: fingerprint
            )
            ?? loadState().flatMap { $0[screenID] }.flatMap(URL.init(string:))
            ?? loadFingerprintState().flatMap {
                WallpaperScreenIdentity.value(in: $0, forFingerprint: fingerprint)
            }.flatMap(URL.init(string:))
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            return false
        }

        show(imageURL: url, for: screen)
        print("[StaticImageOverlay] Restored previous static wallpaper for reconnected display: \(screen.localizedName)")
        return true
    }

    /// Removes persistence for one disconnected display without touching the
    /// overlay windows or image registrations of other displays.
    func discardPersistedImageState(screenID: String, fingerprint: String) {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("overlay.discard", ["id": screenID, "fingerprint": fingerprint]); return }
        invalidatePresentation(for: screenID)
        imageByScreen.removeValue(forKey: screenID)
        imageByScreenFingerprint.removeValue(forKey: fingerprint)
        imageSizes.removeValue(forKey: screenID)
        imageLetterboxContentCrops.removeValue(forKey: screenID)
        imageLetterboxAnalysisTasks.removeValue(forKey: screenID)?.cancel()
        persistState()
    }

    // MARK: - 窗口创建

    private func createWindow(for screen: NSScreen, imageURL: URL) {
        guard !isTerminating, BackgroundRuntimeRole.allowsDesktopRendering else { return }
        let screenID = screen.wallpaperScreenIdentifier
        let frame = screen.frame

        let window = StaticImageOverlayWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.setFrame(frame, display: true)
        // 与 VideoWallpaperManager 视频壁纸窗口一致：正常 desktop 级，沉浸态 screenSaver 级
        window.level = isImmersionModeActive
            ? ImmersionModeManager.wallpaperWindowLevel
            : .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // 与 VideoWallpaperManager 视频窗口一致的菜单栏采样契约：按半透明层合成
        // （alphaValue≈1 视觉无差别），避免 macOS 27 菜单栏背板采样冻结在不透明表面。
        window.isOpaque = false
        window.alphaValue = 0.99999
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isMovable = false
        window.animationBehavior = .none

        updateContentView(of: window, imageURL: imageURL, screenID: screenID, screen: screen)

        imageWindows[screenID] = window
        window.orderFrontRegardless()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    /// 设置/更新窗口内容视图，使用 CropLayoutEngine 实现与视频壁纸一致的裁切逻辑。
    private func updateContentView(of window: NSWindow, imageURL: URL, screenID: String, screen: NSScreen) {
        let size = screen.frame.size
        let cropView = StaticCropImageView(frame: CGRect(origin: .zero, size: size))
        let img = NSImage(contentsOf: imageURL)
        cropView.image = img
        window.contentView = cropView
        applyCropToWindow(window, screenID: screenID, screen: screen)
    }

    /// 对指定屏幕的 overlay 窗口应用当前 crop 配置（与 VideoWallpaperManager.applyCropToScreen 逻辑一致）。
    private func applyCropToWindow(_ window: NSWindow, screenID: String, screen: NSScreen) {
        guard let cropView = window.contentView as? StaticCropImageView else { return }

        let settings = DisplayCropSettingsStore.shared.settings(for: screen)
        let contentCrop = autoRemoveImageLetterboxEnabled
            && (!settings.isEnabled || settings.displayMode == .fill) ? imageLetterboxContentCrops[screenID] : nil
        guard settings.shouldApplyCrop else {
            window.backgroundColor = .black
            if let contentCrop {
                let layout = CropLayout(
                    wallpaperCropRect: contentCrop,
                    viewportRect: .full,
                    letterboxColor: CGColor(gray: 0, alpha: 1)
                )
                cropView.applyCropLayout(layout)
            } else {
                cropView.applyCropLayout(nil)
            }
            return
        }
        let pixelSize = CGSize(width: screen.frame.width * screen.backingScaleFactor,
                               height: screen.frame.height * screen.backingScaleFactor)
        let wallpaperSize = imageSizes[screenID] ?? pixelSize
        let layoutWallpaperSize: CGSize
        if let contentCrop {
            layoutWallpaperSize = CGSize(
                width: max(1, wallpaperSize.width * contentCrop.w),
                height: max(1, wallpaperSize.height * contentCrop.h)
            )
        } else {
            layoutWallpaperSize = wallpaperSize
        }
        let layout = CropLayoutEngine.compute(
            wallpaperSize: layoutWallpaperSize,
            screenSize: pixelSize,
            settings: settings)
        cropView.applyCropLayout(applyingSourceContentCrop(contentCrop, to: layout))
        window.backgroundColor = NSColor(cgColor: layout.letterboxColor) ?? .black
    }

    private func applyingSourceContentCrop(_ contentCrop: UnitRect?, to layout: CropLayout) -> CropLayout {
        guard let contentCrop else { return layout }
        let crop = layout.wallpaperCropRect
        let combinedCrop = UnitRect(
            x: contentCrop.x + crop.x * contentCrop.w,
            y: contentCrop.y + crop.y * contentCrop.h,
            w: crop.w * contentCrop.w,
            h: crop.h * contentCrop.h
        )
        return CropLayout(
            wallpaperCropRect: combinedCrop,
            viewportRect: layout.viewportRect,
            letterboxColor: layout.letterboxColor,
            isTiled: layout.isTiled
        )
    }

    // MARK: - 刷新（屏幕插拔 / crop 变更）

    /// 该屏当前是否有动态壁纸（本机视频 / 场景·web renderer）持有桌面。
    /// 静态 overlay 的一切"重新前置/重建"动作都必须先过这道闸，防止
    /// 过渡期遗漏清理的残留静态层盖住动态壁纸（切 Space 后表现为静态壁纸顶替动态）。
    static func isDynamicWallpaperLive(on screen: NSScreen) -> Bool {
        VideoWallpaperManager.shared.hasNativeVideoWallpaper(on: [screen])
            || WallpaperEngineXBridge.shared.hasLivePresentation(on: screen)
    }

    func refreshWindows() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("overlay.staticRefresh", [:]); return }

        let currentScreenIDs = Set(NSScreen.screens.map { $0.wallpaperScreenIdentifier })
        for screenID in Array(presentationRequests.keys) where !currentScreenIDs.contains(screenID) {
            invalidatePresentation(for: screenID)
        }
        // 签名 = 当前屏｜已挂载窗口屏｜已记录图片屏，三者都没变说明这次刷新没有
        // 实际动作要做；连续重复时降级为 debug（与 ExternalDisplay 同口径）。
        let currentScreenList = currentScreenIDs.sorted().joined(separator: ",")
        let windowScreenList = imageWindows.keys.sorted().joined(separator: ",")
        let imageScreenList = imageByScreen.keys.sorted().joined(separator: ",")
        let refreshSignature = [currentScreenList, windowScreenList, imageScreenList]
            .joined(separator: "|")
        let refreshMetadata: [String: Any] = [
            "currentScreens": currentScreenList,
            "windowScreens": windowScreenList,
            "imageScreens": imageScreenList
        ]
        if refreshSignature == lastLoggedRefreshSignature,
           Date().timeIntervalSince(lastLoggedRefreshAt) < 15 {
            AppLogger.debug(.wallpaper, "Static overlay refresh windows (重复刷新已合并)", metadata: refreshMetadata)
        } else {
            lastLoggedRefreshSignature = refreshSignature
            lastLoggedRefreshAt = Date()
            AppLogger.error(.wallpaper, "Static overlay refresh windows", metadata: refreshMetadata)
        }
        // 移除已断开屏幕的窗口；screenID 级映射可清，fingerprint 级保留供重插恢复
        for (screenID, window) in Array(imageWindows) {
            if !currentScreenIDs.contains(screenID) {
                AppLogger.error(.wallpaper, "Static overlay removing disconnected window", metadata: ["screenID": screenID])
                window.orderOut(nil)
                window.contentView = nil
                imageWindows.removeValue(forKey: screenID)
                imageSizes.removeValue(forKey: screenID)
                imageLetterboxContentCrops.removeValue(forKey: screenID)
                imageLetterboxAnalysisTasks.removeValue(forKey: screenID)?.cancel()
                // 不删 imageByScreenFingerprint；只去掉失效的 screenID 键
                imageByScreen.removeValue(forKey: screenID)
            }
        }
        // 同步现有窗口帧 + 重建缺失窗口
        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            if let window = imageWindows[screenID] {
                window.setFrame(screen.frame, display: true)
                window.contentView?.frame = CGRect(origin: .zero, size: screen.frame.size)
                // 刷新时也重新应用 crop（屏幕分辨率可能变了）
                applyCropToWindow(window, screenID: screenID, screen: screen)
            } else if let imageURL = imageByScreen[screenID] {
                // 屏幕重连且本管理器记录过该屏图片 → 重建。
                // 但动态壁纸在播时禁止重建：hide()/hideAll() 只摘窗口保留记录，
                // 唤醒/屏幕参数变化走到这里会把残留静态图重新顶到动态窗口上方。
                guard !Self.isDynamicWallpaperLive(on: screen) else {
                    AppLogger.error(.wallpaper, "Static overlay rebuild suppressed: dynamic wallpaper live", metadata: [
                        "screenID": screenID,
                        "source": "screenID-state",
                        "image": imageURL.lastPathComponent
                    ])
                    continue
                }
                show(imageURL: imageURL, for: screen)
            } else if let imageURL = WallpaperScreenIdentity.value(
                in: imageByScreenFingerprint,
                forFingerprint: screen.wallpaperScreenFingerprint
            ) {
                guard !Self.isDynamicWallpaperLive(on: screen) else {
                    AppLogger.error(.wallpaper, "Static overlay rebuild suppressed: dynamic wallpaper live", metadata: [
                        "screenID": screenID,
                        "source": "fingerprint-state",
                        "image": imageURL.lastPathComponent
                    ])
                    continue
                }
                show(imageURL: imageURL, for: screen)
            }
        }
    }

    private static func currentScreenExists(screenID: String, fingerprint: String) -> Bool {
        NSScreen.screens.contains { screen in
            screen.wallpaperScreenIdentifier == screenID ||
            screen.wallpaperScreenFingerprint == fingerprint
        }
    }

    func refreshAutoRemoveImageLetterbox() {
        if BackgroundRuntimeRole.isRemoteUI { BackgroundRuntimeBridge.send("overlay.imageLetterbox", [:]); return }

        guard autoRemoveImageLetterboxEnabled else {
            for task in imageLetterboxAnalysisTasks.values { task.cancel() }
            imageLetterboxAnalysisTasks.removeAll()
            imageLetterboxAnalysisTokens.removeAll()
            imageLetterboxContentCrops.removeAll()
            for screen in NSScreen.screens {
                let screenID = screen.wallpaperScreenIdentifier
                if let window = imageWindows[screenID] {
                    applyCropToWindow(window, screenID: screenID, screen: screen)
                }
            }
            return
        }

        for screen in NSScreen.screens {
            let screenID = screen.wallpaperScreenIdentifier
            guard let imageURL = imageByScreen[screenID] else { continue }
            Task { @MainActor in
                _ = await self.refreshImageLetterboxCrop(screenID: screenID, imageURL: imageURL)
            }
        }
    }

    private var autoRemoveImageLetterboxEnabled: Bool {
        WaifuXPreferences.shared.object(forKey: "auto_remove_video_letterbox") as? Bool ?? false
    }

    func preparedSystemWallpaperURL(for imageURL: URL) async -> URL {
        guard autoRemoveImageLetterboxEnabled else {
            return imageURL
        }
        return await StaticImageLetterboxAnalyzer.croppedImageFileURL(for: imageURL) ?? imageURL
    }

    private func imageLetterboxCropIfNeeded(screenID: String, imageURL: URL) async -> UnitRect? {
        guard autoRemoveImageLetterboxEnabled else { return nil }
        let cacheKey = imageLetterboxCacheKey(for: imageURL)
        if let cached = imageLetterboxCropCache[cacheKey] {
            return cached
        }
        if imageLetterboxNoCropCache.contains(cacheKey) {
            return nil
        }
        if let existingTask = imageLetterboxAnalysisTasks[screenID] {
            return await existingTask.value
        }

        let token = UUID()
        let task = Task.detached(priority: .utility) {
            await StaticImageLetterboxAnalyzer.analyze(url: imageURL)
        }
        imageLetterboxAnalysisTokens[screenID] = token
        imageLetterboxAnalysisTasks[screenID] = task
        let crop = await task.value
        guard !task.isCancelled, imageLetterboxAnalysisTokens[screenID] == token else { return nil }
        imageLetterboxAnalysisTasks.removeValue(forKey: screenID)
        imageLetterboxAnalysisTokens.removeValue(forKey: screenID)
        if let crop {
            imageLetterboxCropCache[cacheKey] = crop
        } else {
            imageLetterboxNoCropCache.insert(cacheKey)
        }
        return crop
    }

    private func refreshImageLetterboxCrop(screenID: String, imageURL: URL) async -> UnitRect? {
        let presentationToken = presentationRequests[screenID]
        let crop = await imageLetterboxCropIfNeeded(screenID: screenID, imageURL: imageURL)
        guard !Task.isCancelled, autoRemoveImageLetterboxEnabled,
              presentationToken != nil, presentationRequests[screenID] == presentationToken else { return crop }
        guard imageByScreen[screenID]?.standardizedFileURL == imageURL.standardizedFileURL else {
            return crop
        }
        if let crop {
            imageLetterboxContentCrops[screenID] = crop
        } else {
            imageLetterboxContentCrops.removeValue(forKey: screenID)
        }
        if let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }),
           let window = imageWindows[screenID] {
            applyCropToWindow(window, screenID: screenID, screen: screen)
        }
        return crop
    }

    private func imageLetterboxCacheKey(for url: URL) -> String {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return url.standardizedFileURL.absoluteString
        }
        let size = values.fileSize ?? 0
        let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.standardizedFileURL.path)|\(size)|\(mtime)"
    }

    // MARK: - 持久化

    private func persistState() {
        let dict = imageByScreen.mapValues { $0.absoluteString }
        let fpDict = imageByScreenFingerprint.mapValues { $0.absoluteString }
        if dict.isEmpty {
            WaifuXPreferences.shared.removeObject(forKey: Self.stateKey)
        } else if let data = try? JSONSerialization.data(withJSONObject: dict),
                  let str = String(data: data, encoding: .utf8) {
            WaifuXPreferences.shared.set(str, forKey: Self.stateKey)
        }
        if fpDict.isEmpty {
            WaifuXPreferences.shared.removeObject(forKey: Self.fingerprintStateKey)
        } else if let data = try? JSONSerialization.data(withJSONObject: fpDict),
                  let str = String(data: data, encoding: .utf8) {
            WaifuXPreferences.shared.set(str, forKey: Self.fingerprintStateKey)
        }
    }

    private func loadState() -> [String: String]? {
        guard let str = WaifuXPreferences.shared.string(forKey: Self.stateKey),
              let data = str.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return nil
        }
        return dict
    }

    private func loadFingerprintState() -> [String: String]? {
        guard let str = WaifuXPreferences.shared.string(forKey: Self.fingerprintStateKey),
              let data = str.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return nil
        }
        return dict
    }

    private func restoreCurrentScreensFromFingerprintStateIfNeeded() {
        guard let savedByFingerprint = loadFingerprintState(), !savedByFingerprint.isEmpty else { return }
        var restored = 0
        for screen in NSScreen.screens {
            let fingerprint = screen.wallpaperScreenFingerprint
            guard let urlString = savedByFingerprint[fingerprint],
                  let url = URL(string: urlString),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            show(imageURL: url, for: screen)
            restored += 1
        }
        if restored > 0 {
            print("[StaticImageOverlay] ✅ 按显示器指纹恢复 \(restored) 屏静态图 overlay")
        }
    }

    // MARK: - 通知

    @objc private func handleSpaceChanged() {
        // Space 切换后延迟重新显示，确保窗口层级正确
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            for (screenID, window) in self.imageWindows {
                guard self.imageByScreen[screenID] != nil,
                      let screen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == screenID }) else {
                    continue
                }
                // 锁屏期间维持旧行为：动态锁屏镜像依赖静态 overlay 展示锁屏壁纸。
                if VideoWallpaperManager.shared.isScreenLocked {
                    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
                    window.orderFrontRegardless()
                    continue
                }
                // 动态壁纸在播时静态 overlay 不得抢前台：跨类型切换遗漏清理的残留
                // overlay 每次切 Space 都会被这里顶到动态窗口上方，表现为
                // “动态壁纸（视频/场景）消失，显示静态壁纸”。此处置保持层级不动
                // （残留窗口藏在动态窗口后方不可见）；跨类型过渡进行中，旧静态层
                // 的可见性由 XBridge 的 keepPresentationFront 持有循环负责，不受影响。
                let nativeVideoLive = VideoWallpaperManager.shared.hasNativeVideoWallpaper(on: [screen])
                let externalLive = WallpaperEngineXBridge.shared.hasLivePresentation(on: screen)
                if nativeVideoLive || externalLive {
                    AppLogger.error(.wallpaper, "Static overlay re-front suppressed: dynamic wallpaper live", metadata: [
                        "screenID": screenID,
                        "nativeVideoLive": nativeVideoLive,
                        "externalLive": externalLive,
                        "image": self.imageByScreen[screenID]?.lastPathComponent ?? ""
                    ])
                    continue
                }
                window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
                window.orderFrontRegardless()
            }
        }
    }

    @objc private func handleScreenParametersChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshWindows()
        }
    }

    @objc private func handleWake() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshWindows()
        }
    }

    @objc private func handleCropDidChange(_ note: Notification) {
        guard let requested = note.userInfo?["screenID"] as? String else { return }
        for screen in NSScreen.screens where requested == "*" || requested == screen.wallpaperScreenIdentifier {
            let id = screen.wallpaperScreenIdentifier
            guard let window = imageWindows[id] else { continue }
            applyCropToWindow(window, screenID: id, screen: screen)
            guard DisplayCropSettingsStore.shared.settings(for: screen).displayMode != .fill,
                  let current = imageByScreen[id] else { continue }
            Task { [weak self] in
                let source = await StaticWallpaperApplyService.originalStaticSourceURL(for: current)
                guard let self, source != current, self.imageByScreen[id] == current,
                      self.imageWindows[id] != nil, !Self.isDynamicWallpaperLive(on: screen) else { return }
                await self.showPrepared(imageURL: source, for: screen, isCurrent: {
                    !Self.isDynamicWallpaperLive(on: screen)
                })
            }
        }
    }
}

private enum StaticImageLetterboxAnalyzer {
    private static let blackLumaThreshold: UInt8 = 28
    private static let edgeBlackRatioThreshold = 0.94
    private static let maxRemovedArea = 0.36
    private static let minRemovedArea = 0.01
    private static let minPairInsetRatio = 0.012
    private static let overscanPixels = 2

    static func analyze(url: URL) async -> UnitRect? {
        let task = Task.detached(priority: .utility) { () -> UnitRect? in
            // Edge ratios need only a small sample. Decoding the full wallpaper
            // and then making another RGBA copy can exceed gigabytes for scans.
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1_024,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceShouldAllowFloat: false
                  ] as CFDictionary), !Task.isCancelled else {
                return nil
            }
            return detectCropRect(in: image)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func croppedImageFileURL(for url: URL) async -> URL? {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let crop = detectCropRect(in: image) else {
                return nil
            }

            let cropRect = pixelCropRect(from: crop, imageWidth: image.width, imageHeight: image.height)
            guard let cropped = image.cropping(to: cropRect) else {
                return nil
            }

            let outputExtension = normalizedOutputExtension(for: url.pathExtension)
            let cacheURL = systemWallpaperCacheURL(for: url, crop: crop, fileExtension: outputExtension)
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                return cacheURL
            }

            do {
                try FileManager.default.createDirectory(
                    at: cacheURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                print("[StaticImageOverlay] ⚠️ 创建系统壁纸裁剪缓存目录失败: \(error)")
                return nil
            }

            guard writeImage(cropped, to: cacheURL, fileExtension: outputExtension) else {
                return nil
            }
            print("[StaticImageOverlay] 🖼️ 系统静态壁纸已生成去黑边缓存: \(cacheURL.lastPathComponent)")
            return cacheURL
        }.value
    }

    private static func detectCropRect(in image: CGImage) -> UnitRect? {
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
        return UnitRect(
            x: Double(cropLeft) / Double(width),
            y: Double(cropTop) / Double(height),
            w: Double(cropW) / Double(width),
            h: Double(cropH) / Double(height)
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
            if isBlackPixel(at: row + x * 4, pixels: pixels) {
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
            if isBlackPixel(at: y * bytesPerRow + x * 4, pixels: pixels) {
                black += 1
            }
            total += 1
            y += step
        }
        return total > 0 ? Double(black) / Double(total) : 0
    }

    private static func isBlackPixel(at index: Int, pixels: [UInt8]) -> Bool {
        guard index + 2 < pixels.count else { return false }
        let r = pixels[index]
        let g = pixels[index + 1]
        let b = pixels[index + 2]
        let luma = (UInt16(r) * 54 + UInt16(g) * 183 + UInt16(b) * 19) >> 8
        return luma <= blackLumaThreshold
    }

    private static func pixelCropRect(from crop: UnitRect, imageWidth: Int, imageHeight: Int) -> CGRect {
        let x = max(0, min(imageWidth - 1, Int((crop.x * Double(imageWidth)).rounded(.down))))
        let y = max(0, min(imageHeight - 1, Int((crop.y * Double(imageHeight)).rounded(.down))))
        let right = max(x + 1, min(imageWidth, Int(((crop.x + crop.w) * Double(imageWidth)).rounded(.up))))
        let bottom = max(y + 1, min(imageHeight, Int(((crop.y + crop.h) * Double(imageHeight)).rounded(.up))))
        return CGRect(x: x, y: y, width: right - x, height: bottom - y)
    }

    private static func normalizedOutputExtension(for sourceExtension: String) -> String {
        switch sourceExtension.lowercased() {
        case "png":
            return "png"
        default:
            return "jpg"
        }
    }

    private static func writeImage(_ image: CGImage, to url: URL, fileExtension: String) -> Bool {
        let outputUTI: CFString = fileExtension == "png"
            ? UTType.png.identifier as CFString
            : UTType.jpeg.identifier as CFString
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, outputUTI, 1, nil) else {
            return false
        }

        let options: [CFString: Any] = fileExtension == "jpg"
            ? [kCGImageDestinationLossyCompressionQuality: 0.95]
            : [:]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    private static func systemWallpaperCacheURL(for url: URL, crop: UnitRect, fileExtension: String) -> URL {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = cacheRoot
            .appendingPathComponent("WaifuX", isDirectory: true)
            .appendingPathComponent("StaticSystemWallpapers", isDirectory: true)
        let key = "\(imageCacheKey(for: url))|\(crop.x),\(crop.y),\(crop.w),\(crop.h)"
        return directory.appendingPathComponent("\(stableHashHex(key)).\(fileExtension)")
    }

    private static func imageCacheKey(for url: URL) -> String {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return url.standardizedFileURL.absoluteString
        }
        let size = values.fileSize ?? 0
        let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.standardizedFileURL.path)|\(size)|\(mtime)"
    }

    private static func stableHashHex(_ string: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

// MARK: - 窗口子类

/// 静态图 overlay 窗口：不可成为 key/main，避免抢焦点（对齐 WallpaperVideoWindow）。
private final class StaticImageOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - 裁切感知的静态图视图

/// 使用与 `WallpaperVideoContainerView` 一致的裁切逻辑：
/// imageLayer（aspectFill）+ layer.frame 偏移 + viewport mask。
/// override backing layer 为 masksToBounds 容器，与视频壁纸 layer 结构完全对齐。
private final class StaticCropImageView: NSView {
    private let imageLayer = CALayer()
    private let presentationTree = WallpaperPresentationLayerTree()
    private var currentLayout: CropLayout?

    /// 保留 CGImage 强引用，防止 AppKit layer display cycle 清掉 contents 后无法恢复。
    private var storedCGImage: CGImage?

    /// 上一次应用的 wallpaperCropRect（归一化），用于 layout 时回退。
    private var currentWallpaperCropRect: UnitRect?

    var image: NSImage? {
        didSet {
            if let image {
                let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                storedCGImage = cg
                imageLayer.contents = cg
            } else {
                storedCGImage = nil
                imageLayer.contents = nil
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // 与 WallpaperVideoContainerView 完全对齐：override backing layer 为 masksToBounds 容器
        let container = CALayer()
        container.masksToBounds = true
        layer = container
        imageLayer.contentsGravity = .resizeAspectFill
        // ⚠️ 不设置 needsDisplayOnBoundsChange：静态 CGImage 不需要 bounds 变化时触发 display。
        // AppKit layer-backed view 在 display cycle 中可能清掉子层 contents，
        // AVPlayerLayer 不受影响（播放器持续刷新），但静态 CGImage 一旦被清就无法恢复。
        imageLayer.frame = bounds
        container.addSublayer(presentationTree.rootLayer)
        presentationTree.contentLayer.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        // 兜底：每次 layout 确保 imageLayer.contents 存在
        // （AppKit display cycle 可能清掉子层 contents，这里及时恢复）
        if imageLayer.contents == nil, let cg = storedCGImage {
            imageLayer.contents = cg
        }
        applyCropLayout(currentLayout)
    }

    @discardableResult
    func applyCropLayout(_ layout: CropLayout?) -> Bool {
        guard let geometry = WallpaperPresentationLayerTree.geometry(for: layout, in: bounds) else {
            AppLogger.warn(.wallpaper, "Static image layout rejected: invalid geometry or tile copy budget exceeded",
                           metadata: ["maximumCopies": WallpaperPresentationLayerTree.maximumTileCopies])
            return false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if imageLayer.contents == nil, let image = storedCGImage { imageLayer.contents = image }
        currentLayout = layout
        currentWallpaperCropRect = layout?.wallpaperCropRect
        presentationTree.apply(geometry, in: bounds)
        imageLayer.contentsGravity = layout == nil ? .resizeAspectFill : .resize
        imageLayer.frame = geometry.sourceFrame
        let viewport = geometry.viewport
        if viewport.insetBy(dx: -0.5, dy: -0.5).contains(bounds) {
            layer?.mask = nil
        } else {
            let mask = layer?.mask ?? CALayer()
            mask.backgroundColor = CGColor(gray: 1, alpha: 1)
            mask.frame = viewport
            layer?.mask = mask
        }
        CATransaction.commit()
        return true
    }

}

// MARK: - Portrait Blur Fill Artifacts

/// 为竖向静态图生成与显示器比例一致的模糊延伸版本。
///
/// 派生文件和原图分开保存，并以源文件指纹 + 目标像素尺寸建立映射，因此不会改写
/// 下载记录、收藏记录或原始图片。映射随派生目录保存，旧原图删除时可精确清理。
actor PortraitBlurFillWallpaperService {
    static let shared = PortraitBlurFillWallpaperService()

    private static let mappingFileName = "mapping.json"
    private static let artifactDirectoryName = "PortraitBlurFill"
    private static let rendererVersion = 1

    private struct MappingDocument: Codable {
        var version: Int
        var artifacts: [String: Artifact]
    }

    private struct Artifact: Codable {
        var sourcePath: String
        var sourceFingerprint: String
        var targetWidth: Int
        var targetHeight: Int
        var outputPath: String
        var createdAt: Date
    }

    private struct RenderRequest: Sendable {
        var sourceURL: URL
        var outputURL: URL
        var targetWidth: Int
        var targetHeight: Int
    }

    private var artifacts: [String: Artifact] = [:]
    private var loadedMappingURL: URL?

    /// 返回给指定显示器使用的派生图；横图或关闭开关时由调用方直接跳过此服务。
    func preparedWallpaperURL(
        for sourceURL: URL,
        targetPixelSize: CGSize,
        derivedWallpapersDirectory: URL
    ) async throws -> URL {
        let targetWidth = max(1, Int(targetPixelSize.width.rounded()))
        let targetHeight = max(1, Int(targetPixelSize.height.rounded()))
        guard targetWidth > 1, targetHeight > 1 else { return sourceURL }

        let sourcePath = sourceURL.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: sourcePath) else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: t("原始壁纸文件不存在")]
            )
        }

        let sourceSize = try Self.pixelSize(of: sourceURL)
        guard sourceSize.height > sourceSize.width else { return sourceURL }

        let artifactDirectory = derivedWallpapersDirectory
            .appendingPathComponent(Self.artifactDirectoryName, isDirectory: true)
        let mappingURL = artifactDirectory.appendingPathComponent(Self.mappingFileName)
        try loadArtifactsIfNeeded(from: mappingURL)

        let sourceFingerprint = try Self.sourceFingerprint(for: sourceURL)
        let key = Self.artifactKey(
            sourceFingerprint: sourceFingerprint,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )

        if let artifact = artifacts[key],
           artifact.sourceFingerprint == sourceFingerprint,
           FileManager.default.fileExists(atPath: artifact.outputPath) {
            return URL(fileURLWithPath: artifact.outputPath)
        }

        try FileManager.default.createDirectory(
            at: artifactDirectory,
            withIntermediateDirectories: true
        )

        let outputURL = artifactDirectory.appendingPathComponent("blur-fill-\(key).jpg")
        let request = RenderRequest(
            sourceURL: sourceURL,
            outputURL: outputURL,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )
        try await Task.detached(priority: .userInitiated) {
            try Self.render(request)
        }.value

        artifacts[key] = Artifact(
            sourcePath: sourcePath,
            sourceFingerprint: sourceFingerprint,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            outputPath: outputURL.path,
            createdAt: .now
        )
        try persistArtifacts(to: mappingURL)
        return outputURL
    }

    /// 将实际显示在桌面上的派生图反查为库记录使用的原图。
    /// 映射读取与已有生成/迁移操作都在 actor 内串行，调用方无需阻塞主线程。
    func originalSourceURL(
        forDerivedWallpaperAt url: URL,
        derivedWallpapersDirectory: URL
    ) -> URL? {
        guard url.isFileURL else { return nil }
        let mappingURL = derivedWallpapersDirectory
            .appendingPathComponent(Self.artifactDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.mappingFileName)
        guard (try? loadArtifactsIfNeeded(from: mappingURL)) != nil else { return nil }
        let path = url.standardizedFileURL.path
        guard let artifact = artifacts.values.first(where: {
            URL(fileURLWithPath: $0.outputPath).standardizedFileURL.path == path
        }) else { return nil }
        return URL(fileURLWithPath: artifact.sourcePath)
    }

    /// 原图被用户删除时移除全部关联派生文件，不影响其他来源的生成结果。
    func removeArtifacts(
        for sourceURL: URL,
        derivedWallpapersDirectory: URL
    ) {
        let artifactDirectory = derivedWallpapersDirectory
            .appendingPathComponent(Self.artifactDirectoryName, isDirectory: true)
        let mappingURL = artifactDirectory.appendingPathComponent(Self.mappingFileName)
        guard (try? loadArtifactsIfNeeded(from: mappingURL)) != nil else { return }

        let sourcePath = sourceURL.standardizedFileURL.path
        let keys = artifacts.compactMap { key, artifact in
            artifact.sourcePath == sourcePath ? key : nil
        }
        guard !keys.isEmpty else { return }

        for key in keys {
            if let outputPath = artifacts[key]?.outputPath {
                try? FileManager.default.removeItem(atPath: outputPath)
            }
            artifacts.removeValue(forKey: key)
        }
        try? persistArtifacts(to: mappingURL)
    }

    /// 下载根目录迁移后，修复 copied mapping.json 中的绝对路径与缓存键。
    func rebaseArtifacts(
        from oldRoot: URL,
        to newRoot: URL,
        derivedWallpapersDirectory: URL
    ) {
        let artifactDirectory = derivedWallpapersDirectory
            .appendingPathComponent(Self.artifactDirectoryName, isDirectory: true)
        let mappingURL = artifactDirectory.appendingPathComponent(Self.mappingFileName)
        guard (try? loadArtifactsIfNeeded(from: mappingURL)) != nil else { return }

        var rebased: [String: Artifact] = [:]
        for artifact in artifacts.values {
            var next = artifact
            next.sourcePath = Self.rebasedPath(
                artifact.sourcePath,
                from: oldRoot.path,
                to: newRoot.path
            )
            next.outputPath = Self.rebasedPath(
                artifact.outputPath,
                from: oldRoot.path,
                to: newRoot.path
            )
            next.sourceFingerprint = Self.rebasedPath(
                artifact.sourceFingerprint,
                from: oldRoot.path,
                to: newRoot.path
            )
            let key = Self.artifactKey(
                sourceFingerprint: next.sourceFingerprint,
                targetWidth: next.targetWidth,
                targetHeight: next.targetHeight
            )
            rebased[key] = next
        }
        artifacts = rebased
        try? persistArtifacts(to: mappingURL)
    }

    /// 单个原图或目录重命名后，更新 mapping.json 中匹配条目的源路径与缓存键，
    /// 确保后续命中缓存及删除原图时能准确清理对应派生文件。
    func rebaseItemArtifacts(
        from oldPath: String,
        to newPath: String,
        derivedWallpapersDirectory: URL
    ) {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return }
        let artifactDirectory = derivedWallpapersDirectory
            .appendingPathComponent(Self.artifactDirectoryName, isDirectory: true)
        let mappingURL = artifactDirectory.appendingPathComponent(Self.mappingFileName)
        guard (try? loadArtifactsIfNeeded(from: mappingURL)) != nil else { return }

        var changed = false
        var rebased: [String: Artifact] = [:]
        for (existingKey, artifact) in artifacts {
            var next = artifact
            var itemChanged = false

            if let updatedSource = WorkshopPathIdentity.replacingPathPrefix(
                artifact.sourcePath,
                from: oldPath,
                to: newPath
            ) {
                let originalSourcePath = artifact.sourcePath
                next.sourcePath = updatedSource
                if artifact.sourceFingerprint.hasPrefix(originalSourcePath + "|") {
                    next.sourceFingerprint = updatedSource
                        + String(artifact.sourceFingerprint.dropFirst(originalSourcePath.count))
                } else if let pipeIndex = artifact.sourceFingerprint.firstIndex(of: "|") {
                    let fpPath = String(artifact.sourceFingerprint[..<pipeIndex])
                    if let updatedFPPath = WorkshopPathIdentity.replacingPathPrefix(
                        fpPath,
                        from: oldPath,
                        to: newPath
                    ) {
                        next.sourceFingerprint = updatedFPPath + String(artifact.sourceFingerprint[pipeIndex...])
                    }
                } else if let updatedFP = WorkshopPathIdentity.replacingPathPrefix(
                    artifact.sourceFingerprint,
                    from: oldPath,
                    to: newPath
                ) {
                    next.sourceFingerprint = updatedFP
                }
                itemChanged = true
            }

            if let updatedOutput = WorkshopPathIdentity.replacingPathPrefix(
                artifact.outputPath,
                from: oldPath,
                to: newPath
            ) {
                next.outputPath = updatedOutput
                itemChanged = true
            }

            if itemChanged {
                changed = true
                let newKey = Self.artifactKey(
                    sourceFingerprint: next.sourceFingerprint,
                    targetWidth: next.targetWidth,
                    targetHeight: next.targetHeight
                )
                rebased[newKey] = next
            } else {
                rebased[existingKey] = artifact
            }
        }

        if changed {
            artifacts = rebased
            try? persistArtifacts(to: mappingURL)
        }
    }

    private func loadArtifactsIfNeeded(from mappingURL: URL) throws {
        guard loadedMappingURL?.standardizedFileURL != mappingURL.standardizedFileURL else {
            return
        }

        loadedMappingURL = mappingURL
        guard FileManager.default.fileExists(atPath: mappingURL.path) else {
            artifacts = [:]
            return
        }

        let data = try Data(contentsOf: mappingURL)
        let document = try JSONDecoder().decode(MappingDocument.self, from: data)
        artifacts = document.version == Self.rendererVersion ? document.artifacts : [:]
    }

    private func persistArtifacts(to mappingURL: URL) throws {
        try FileManager.default.createDirectory(
            at: mappingURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let document = MappingDocument(
            version: Self.rendererVersion,
            artifacts: artifacts
        )
        let data = try JSONEncoder().encode(document)
        try data.write(to: mappingURL, options: .atomic)
    }

    private nonisolated static func pixelSize(of sourceURL: URL) throws -> CGSize {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: t("无法读取原始壁纸尺寸")]
            )
        }

        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let shouldSwapDimensions = (5...8).contains(orientation)
        let width = CGFloat(shouldSwapDimensions ? rawHeight.intValue : rawWidth.intValue)
        let height = CGFloat(shouldSwapDimensions ? rawWidth.intValue : rawHeight.intValue)
        return CGSize(width: width, height: height)
    }

    private nonisolated static func sourceFingerprint(for sourceURL: URL) throws -> String {
        let standardized = sourceURL.standardizedFileURL
        let values = try standardized.resourceValues(forKeys: [
            .fileSizeKey,
            .contentModificationDateKey
        ])
        let size = values.fileSize ?? 0
        let modifiedAt = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(standardized.path)|\(size)|\(modifiedAt)"
    }

    private nonisolated static func artifactKey(
        sourceFingerprint: String,
        targetWidth: Int,
        targetHeight: Int
    ) -> String {
        let raw = "\(rendererVersion)|\(sourceFingerprint)|\(targetWidth)x\(targetHeight)"
        let hash = SHA256.hash(data: Data(raw.utf8))
        return hash.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func rebasedPath(
        _ value: String,
        from oldPrefix: String,
        to newPrefix: String
    ) -> String {
        guard value == oldPrefix || value.hasPrefix(oldPrefix + "/") else {
            return value
        }
        return newPrefix + String(value.dropFirst(oldPrefix.count))
    }

    private nonisolated static func render(_ request: RenderRequest) throws {
        guard let source = CGImageSourceCreateWithURL(request.sourceURL as CFURL, nil) else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: t("无法解码原始壁纸")]
            )
        }

        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let sourceImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: t("无法解码原始壁纸图像")]
            )
        }

        let orientation = (
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        )?[kCGImagePropertyOrientation] as? NSNumber
        let orientedSourceImage = CIImage(cgImage: sourceImage)
            .oriented(forExifOrientation: Int32(orientation?.intValue ?? 1))
        let sourceExtent = orientedSourceImage.extent.integral
        let sourceImageCI = orientedSourceImage.transformed(by: CGAffineTransform(
            translationX: -sourceExtent.origin.x,
            y: -sourceExtent.origin.y
        ))
        let sourceWidth = sourceExtent.width
        let sourceHeight = sourceExtent.height
        let targetWidth = CGFloat(request.targetWidth)
        let targetHeight = CGFloat(request.targetHeight)
        guard sourceWidth > 0, sourceHeight > 0 else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: t("壁纸图像尺寸无效")]
            )
        }

        let targetRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)

        // 背景使用 aspect-fill 后的同一图片，模糊并略微压暗；前景完整保留原图。
        let backgroundScale = max(targetWidth / sourceWidth, targetHeight / sourceHeight)
        let backgroundWidth = sourceWidth * backgroundScale
        let backgroundHeight = sourceHeight * backgroundScale
        let background = sourceImageCI.transformed(by: CGAffineTransform(
            a: backgroundScale,
            b: 0,
            c: 0,
            d: backgroundScale,
            tx: (targetWidth - backgroundWidth) / 2,
            ty: (targetHeight - backgroundHeight) / 2
        ))
        let blurRadius = min(120, max(42, min(targetWidth, targetHeight) * 0.075))
        let blurredBackground = background
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
            .cropped(to: targetRect)
        let darkenedBackground = CIImage(
            color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.18)
        )
        .cropped(to: targetRect)
        .composited(over: blurredBackground)

        let foregroundScale = min(targetWidth / sourceWidth, targetHeight / sourceHeight)
        let foregroundWidth = sourceWidth * foregroundScale
        let foregroundHeight = sourceHeight * foregroundScale
        let foreground = sourceImageCI.transformed(by: CGAffineTransform(
            a: foregroundScale,
            b: 0,
            c: 0,
            d: foregroundScale,
            tx: (targetWidth - foregroundWidth) / 2,
            ty: (targetHeight - foregroundHeight) / 2
        ))
        let finalImage = foreground
            .composited(over: darkenedBackground)
            .cropped(to: targetRect)

        let context = CIContext(options: [.workingColorSpace: NSNull()])
        guard let renderedImage = context.createCGImage(finalImage, from: targetRect) else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: t("无法渲染模糊填充壁纸")]
            )
        }

        let temporaryURL = request.outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).tmp")
        guard let destination = CGImageDestinationCreateWithURL(
            temporaryURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: t("无法创建模糊填充壁纸文件")]
            )
        }

        CGImageDestinationAddImage(
            destination,
            renderedImage,
            [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(
                domain: "PortraitBlurFillWallpaper",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: t("无法写入模糊填充壁纸文件")]
            )
        }

        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: request.outputURL.path) {
            try fileManager.removeItem(at: request.outputURL)
        }
        try fileManager.moveItem(at: temporaryURL, to: request.outputURL)
    }
}
