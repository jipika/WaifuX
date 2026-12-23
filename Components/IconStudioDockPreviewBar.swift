import AppKit
import Combine
import ImageIO
import Kingfisher
import SwiftUI

// MARK: - 窗口所在屏幕。切换显示器时不能沿用主屏或另一个窗口的壁纸。

private struct StudioScreenProbe: NSViewRepresentable {
    @Binding var screen: NSScreen?

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.target = $screen
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) { view.target = $screen }

    final class Probe: NSView {
        var target: Binding<NSScreen?>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(updateScreen),
                                   name: NSWindow.didChangeScreenNotification, object: window)
            }
            updateScreen()
        }

        @objc private func updateScreen() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.target?.wrappedValue = self.window?.screen
            }
        }
    }
}

private struct StudioLockScreenCover: Sendable {
    let url: URL
    let isPrecomposed: Bool
}

private enum StudioLockScreenCoverResolver {
    private static let appGroupID = "group.com.waifux.app"
    private static let prefsFileName = "waifux-wallpaper-prefs.json"
    private static let displayInstancesFileName = "waifux-display-instances.json"

    private struct PrefsFile: Decodable {
        let currentVideoPath: String?
        let currentImagePath: String?
        let currentVideoPaths: [String: String]?
        let currentImagePaths: [String: String]?
        let precomposedImagePaths: Set<String>?
    }

    private struct DisplayInstance: Decodable {
        let id: String
        let displayID: UInt32
        let thumbnailPath: String?
    }

    /// 仅读取推送到该屏锁屏的原尺寸静态图（`WallpaperImages/`），绝不在这里返回低清 `WallpaperCache/thumbnails/` 缩略图。
    static func resolveFullResImage(for screenID: String) -> StudioLockScreenCover? {
        guard !BackgroundRuntimeRole.isIsolatedTest,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            return nil
        }
        let fm = FileManager.default
        let prefsURL = container.appendingPathComponent(prefsFileName)
        let prefs = (try? Data(contentsOf: prefsURL)).flatMap { try? JSONDecoder().decode(PrefsFile.self, from: $0) }
        let precomposed = prefs?.precomposedImagePaths ?? []

        if let displayID = UInt32(screenID) {
            let key = "display-\(displayID)"
            if let imagePath = prefs?.currentImagePaths?[key], !imagePath.isEmpty,
               fm.fileExists(atPath: imagePath) {
                return StudioLockScreenCover(
                    url: URL(fileURLWithPath: imagePath),
                    isPrecomposed: precomposed.contains(imagePath)
                )
            }
        }

        // 仅在没有分屏记录时回退 legacy 全局静态图。
        let hasPerDisplayEntries = !(prefs?.currentImagePaths?.isEmpty ?? true)
            || !(prefs?.currentVideoPaths?.isEmpty ?? true)
        if !hasPerDisplayEntries,
           let imagePath = prefs?.currentImagePath, !imagePath.isEmpty,
           fm.fileExists(atPath: imagePath) {
            return StudioLockScreenCover(
                url: URL(fileURLWithPath: imagePath),
                isPrecomposed: precomposed.contains(imagePath)
            )
        }

        return nil
    }

    /// App Group 里给系统设置壁纸选择器用的低清缩略图（480×270 / 1024×576），只作无高清封面时的兜底。
    static func resolveFallbackThumbnail(for screenID: String) -> StudioLockScreenCover? {
        guard !BackgroundRuntimeRole.isIsolatedTest,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            return nil
        }
        let fm = FileManager.default
        let prefsURL = container.appendingPathComponent(prefsFileName)
        let prefs = (try? Data(contentsOf: prefsURL)).flatMap { try? JSONDecoder().decode(PrefsFile.self, from: $0) }
        let thumbDir = container.appendingPathComponent(AppGroupCacheBudget.thumbnailDirectoryName, isDirectory: true)

        if let displayID = UInt32(screenID) {
            let key = "display-\(displayID)"

            let instancesURL = container.appendingPathComponent(displayInstancesFileName)
            if let data = try? Data(contentsOf: instancesURL),
               let instances = try? JSONDecoder().decode([DisplayInstance].self, from: data),
               let thumbPath = instances.first(where: { $0.displayID == displayID })?.thumbnailPath,
               !thumbPath.isEmpty,
               fm.fileExists(atPath: thumbPath) {
                return StudioLockScreenCover(url: URL(fileURLWithPath: thumbPath), isPrecomposed: false)
            }

            if let videoPath = prefs?.currentVideoPaths?[key], !videoPath.isEmpty {
                let videoID = URL(fileURLWithPath: videoPath).deletingPathExtension().lastPathComponent
                let thumbURL = thumbDir.appendingPathComponent("\(videoID).jpg")
                if fm.fileExists(atPath: thumbURL.path) {
                    return StudioLockScreenCover(url: thumbURL, isPrecomposed: false)
                }
            }
        }

        let hasPerDisplayEntries = !(prefs?.currentImagePaths?.isEmpty ?? true)
            || !(prefs?.currentVideoPaths?.isEmpty ?? true)
        if !hasPerDisplayEntries,
           let videoPath = prefs?.currentVideoPath, !videoPath.isEmpty {
            let videoID = URL(fileURLWithPath: videoPath).deletingPathExtension().lastPathComponent
            let thumbURL = thumbDir.appendingPathComponent("\(videoID).jpg")
            if fm.fileExists(atPath: thumbURL.path) {
                return StudioLockScreenCover(url: thumbURL, isPrecomposed: false)
            }
        }

        return nil
    }
}

private enum StudioLibraryHDCoverResolver {
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm"]

    struct RecordSnapshot: Sendable {
        let itemID: String?
        let localFileURL: URL
        let primaryBakedVideoURL: URL?
        let activeTimeVariantID: String?
        let activeTimeVariantVideoURL: URL?
        let activeTimeVariantPosterURL: URL?
        let bakedArtifact: SceneBakeArtifact?
        let posterURL: URL?
        let thumbnailURL: URL
        let context: LibraryThumbnailLookupContext
    }

    @MainActor
    static func snapshot(for url: URL) -> RecordSnapshot {
        let record = matchingDownloadRecord(for: url)
        let itemID = record?.item.id ?? inferredWorkshopItemID(from: url)
        let targetVariant: TimeBakeVariant? = {
            guard let bundle = record?.timeBakeBundle, bundle.isEnabledAndActive else { return nil }
            return bundle.targetVariant(at: .now)
        }()
        let primaryBaked = record?.sceneBakeArtifact.flatMap {
            $0.videoPath.isEmpty ? nil : URL(fileURLWithPath: $0.videoPath, isDirectory: false)
        }
        let variantVideo = targetVariant?.artifact.flatMap {
            $0.videoPath.isEmpty ? nil : URL(fileURLWithPath: $0.videoPath, isDirectory: false)
        }
        let variantPoster = targetVariant?.fullFramePosterURL
        return RecordSnapshot(
            itemID: itemID,
            localFileURL: url,
            primaryBakedVideoURL: primaryBaked,
            activeTimeVariantID: targetVariant?.id,
            activeTimeVariantVideoURL: variantVideo,
            activeTimeVariantPosterURL: variantPoster,
            bakedArtifact: targetVariant?.artifact ?? record?.sceneBakeArtifact,
            posterURL: record?.item.posterURL,
            thumbnailURL: record?.item.thumbnailURL ?? url,
            context: VideoThumbnailCache.libraryLookupContext()
        )
    }

    /// 精确匹配 localFilePath → 烘焙 MP4（含多时段变体）→ 父子目录最长匹配（Workshop 子目录或工程内视频文件）。
    @MainActor
    private static func matchingDownloadRecord(for url: URL) -> MediaDownloadRecord? {
        guard url.isFileURL else { return nil }
        if let exact = MediaLibraryService.shared.downloadRecord(forLocalFilePath: url.path) {
            return exact
        }
        let target = url.standardizedFileURL.path
        let activeRecords = MediaLibraryService.shared.downloadedItems

        if let exactStandardized = activeRecords.first(where: {
            URL(fileURLWithPath: $0.localFilePath).standardizedFileURL.path == target
        }) {
            return exactStandardized
        }

        if let bakedHit = activeRecords.first(where: { record in
            if let path = record.sceneBakeArtifact?.videoPath, !path.isEmpty,
               URL(fileURLWithPath: path).standardizedFileURL.path == target {
                return true
            }
            return record.allProtectedBakeArtifactURLs.contains { $0.standardizedFileURL.path == target }
        }) {
            return bakedHit
        }

        var bestMatch: (record: MediaDownloadRecord, pathLength: Int)?
        for record in activeRecords {
            let stored = URL(fileURLWithPath: record.localFilePath).standardizedFileURL.path
            guard !stored.isEmpty else { continue }
            if target.hasPrefix(stored + "/") || stored.hasPrefix(target + "/") {
                if bestMatch == nil || stored.count > bestMatch!.pathLength {
                    bestMatch = (record, stored.count)
                }
            }
        }
        return bestMatch?.record
    }

    private static func inferredWorkshopItemID(from url: URL) -> String? {
        for component in url.standardizedFileURL.pathComponents.reversed() where component.hasPrefix("workshop_") {
            let suffix = component.dropFirst("workshop_".count)
            if !suffix.isEmpty, suffix.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
                return component
            }
        }
        return nil
    }

    static func isHighResPosterCandidate(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let name = url.lastPathComponent.lowercased()
        if name.hasPrefix("list_") { return false }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        if stem.hasPrefix("preview") { return false }
        return true
    }

    /// 离线/磁盘高清静态抽帧候选，与「我的库」共享 `Covers/` 与 `VideoThumbnails/` 路径规则，但跳过 `list_*` 列表小图。
    static func resolveCachedHDCoverURLs(for snapshot: RecordSnapshot) -> (images: [URL], videos: [URL]) {
        let fm = FileManager.default
        let dirs = [snapshot.context.covers, snapshot.context.videoCache]
        var images: [URL] = []
        var seenImages = Set<String>()

        func appendImageIfPresent(_ url: URL?) {
            guard let url, url.isFileURL else { return }
            let key = url.standardizedFileURL.path
            guard seenImages.insert(key).inserted, fm.fileExists(atPath: key) else { return }
            images.append(url)
        }

        var videos: [URL] = []
        var seenVideos = Set<String>()
        func appendVideoIfPresent(_ url: URL?) {
            guard let url, url.isFileURL else { return }
            let key = url.standardizedFileURL.path
            guard videoExtensions.contains(url.pathExtension.lowercased()),
                  seenVideos.insert(key).inserted,
                  fm.fileExists(atPath: key) else { return }
            videos.append(url)
        }

        appendVideoIfPresent(snapshot.localFileURL)
        appendVideoIfPresent(snapshot.activeTimeVariantVideoURL)
        appendVideoIfPresent(snapshot.primaryBakedVideoURL)
        if videos.isEmpty, let workshopVideo = MediaItem.resolveLocalVideoFile(from: snapshot.localFileURL) {
            appendVideoIfPresent(workshopVideo)
        }

        // 1. 时段变体专属高清抽帧（优先匹配当前时段，不跨时段串图）
        appendImageIfPresent(snapshot.activeTimeVariantPosterURL)
        if let itemID = snapshot.itemID {
            let inferredVariant = snapshot.activeTimeVariantID
                ?? VideoThumbnailCache.inferredTimeVariantID(fromBakedVideoURL: snapshot.activeTimeVariantVideoURL)
                ?? VideoThumbnailCache.inferredTimeVariantID(fromBakedVideoURL: snapshot.primaryBakedVideoURL)
                ?? VideoThumbnailCache.inferredTimeVariantID(fromBakedVideoURL: snapshot.localFileURL)
            if let variantToken = sanitizedVariantToken(inferredVariant) {
                let variantName = "scene_bake_\(itemID.md5)_\(variantToken).jpg"
                for dir in dirs {
                    appendImageIfPresent(dir.appendingPathComponent(variantName, isDirectory: false))
                }
            }

            // 2. Scene / Web 烘焙高清静态封面（Covers/scene_bake_<itemID.md5>.jpg，最高 4K）
            let bakeName = "scene_bake_\(itemID.md5).jpg"
            for dir in dirs {
                appendImageIfPresent(dir.appendingPathComponent(bakeName, isDirectory: false))
            }
        }

        // 3. 烘焙视频 / 普通视频的高清抽帧（Covers/poster_wallpaper_<relativeKey.md5>.jpg，最高 4K）
        let rootPath = snapshot.context.root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        for video in videos {
            let path = video.standardizedFileURL.path
            let relativeKey = path.hasPrefix(rootPrefix) ? "lib:" + String(path.dropFirst(rootPrefix.count)) : path
            appendImageIfPresent(snapshot.context.covers.appendingPathComponent("poster_wallpaper_\(relativeKey.md5).jpg", isDirectory: false))
            appendImageIfPresent(snapshot.context.covers.appendingPathComponent("poster_wallpaper_\(path.md5).jpg", isDirectory: false))
            appendImageIfPresent(snapshot.context.videoCache.appendingPathComponent("poster_wallpaper_\(path.md5).jpg", isDirectory: false))
        }

        return (images, videos)
    }

    private static func sanitizedVariantToken(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return cleaned.isEmpty ? nil : cleaned
    }
}

@MainActor
private final class StudioLockScreenPrefsObserver: ObservableObject {
    @Published private(set) var revision = 0

    init() {
        guard !BackgroundRuntimeRole.isIsolatedTest else { return }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let target = Unmanaged<StudioLockScreenPrefsObserver>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor [weak target] in
                    target?.revision &+= 1
                }
            },
            "com.waifux.app.wallpaper.prefsChanged" as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
    }
}

private struct StudioWallpaperRequest: Equatable, Sendable {
    let screenID: String
    let managed: URL?
    let poster: URL?
    let revision: Int
    let pixelLimit: Int

    func hasSameSource(as other: Self) -> Bool {
        screenID == other.screenID && managed == other.managed && poster == other.poster
    }

    // 只复用当前横幅持有的那一张图，不为每个桌面或窗口另建常驻缓存。
    struct Frame: Sendable {
        let url: URL
        let modified: Date?
        let byteCount: Int?
        let isPrecomposed: Bool
        let image: CGImage
    }

    @MainActor
    func load(on screen: NSScreen, reusing previous: Frame? = nil) async -> Frame? {
        guard !Task.isCancelled, screen.wallpaperScreenIdentifier == screenID else { return nil }
        let lockScreenEnabled = WaifuXPreferences.shared.object(forKey: "dynamic_lock_screen_enabled") as? Bool ?? true

        // 1. WaifuX 接管该屏且开启锁屏同步时，优先读取锁屏原尺寸静态图（WallpaperImages/）。
        //    若该屏锁屏推送的是视频（含烘焙视频），currentImagePaths 为空，跳过低清缩略图，继续走下方高清抽帧链路。
        if managed != nil, lockScreenEnabled {
            let id = screenID
            let cover = await Task.detached(priority: .utility) {
                StudioLockScreenCoverResolver.resolveFullResImage(for: id)
            }.value
            if let cover,
               let frame = await decode(cover.url, isPrecomposed: cover.isPrecomposed, reusing: previous) {
                return frame
            }
        }
        guard !Task.isCancelled else { return nil }

        // 2. 仅在 WaifuX 没有接管该屏时读取系统桌面。接管中的失效路径不能回退到旧壁纸。
        guard let url = managed ?? NSWorkspace.shared.desktopImageURL(for: screen), url.isFileURL else { return nil }
        if managed == nil || LocalImageThumbnailCache.isRasterImageFile(url) {
            return await decode(url, isPrecomposed: false, reusing: previous)
        }

        // 3. 原生视频播放器的高清 poster（过滤掉 list_* 小图和 Workshop preview.*）。
        if let poster, StudioLibraryHDCoverResolver.isHighResPosterCandidate(poster),
           let frame = await decode(poster, isPrecomposed: false, reusing: previous) {
            return frame
        }
        guard !Task.isCancelled else { return nil }

        // 4. 复用「我的库」同一套 Covers/ & VideoThumbnails/ 封面存储，但优先取高清抽帧（scene_bake_* / poster_wallpaper_* / scene_realtime_*），不走 768px list_*。
        let snapshot = StudioLibraryHDCoverResolver.snapshot(for: url)
        let resolved = await Task.detached(priority: .utility) {
            StudioLibraryHDCoverResolver.resolveCachedHDCoverURLs(for: snapshot)
        }.value
        guard !Task.isCancelled else { return nil }

        for candidate in resolved.images {
            if let frame = await decode(candidate, isPrecomposed: false, reusing: previous) {
                return frame
            }
        }
        guard !Task.isCancelled else { return nil }

        if let itemID = snapshot.itemID,
           let realtime = await LibraryThumbnailDiskReader.shared.realtimePoster(itemID: itemID, context: snapshot.context),
           let frame = await decode(realtime, isPrecomposed: false, reusing: previous) {
            return frame
        }
        guard !Task.isCancelled else { return nil }

        // 5. 本地视频或烘焙视频尚无高清抽帧缓存时，按需抽一张高清静态帧（最高 4K）并落盘复用。
        if let firstVideo = resolved.videos.first,
           let generated = await VideoThumbnailCache.shared.posterJPEGFileURL(forLocalVideo: firstVideo),
           let frame = await decode(generated, isPrecomposed: false, reusing: previous) {
            return frame
        }
        guard !Task.isCancelled else { return nil }

        // 6. 以上高清源都缺失时，再兜底使用锁屏实例缩略图或库列表缩略图。
        if lockScreenEnabled {
            let id = screenID
            let fallbackCover = await Task.detached(priority: .utility) {
                StudioLockScreenCoverResolver.resolveFallbackThumbnail(for: id)
            }.value
            if let fallbackCover,
               let frame = await decode(fallbackCover.url, isPrecomposed: fallbackCover.isPrecomposed, reusing: previous) {
                return frame
            }
        }
        guard !Task.isCancelled else { return nil }

        let lookup = LibraryThumbnailLookupRequest(
            itemID: snapshot.itemID ?? url.path,
            localFileURL: url,
            bakedVideoURL: snapshot.activeTimeVariantVideoURL ?? snapshot.primaryBakedVideoURL,
            bakedArtifact: snapshot.bakedArtifact,
            posterURL: snapshot.posterURL,
            thumbnailURL: snapshot.thumbnailURL,
            context: snapshot.context,
            isFolderPreview: false
        )
        let result = await LibraryThumbnailDiskReader.shared.resolve(lookup, prioritizeVisible: true)
        for candidate in [result.thumbnailURL, result.localGIFURL].compactMap({ $0 }) {
            if let frame = await decode(candidate, isPrecomposed: false, reusing: previous) { return frame }
        }
        return nil
    }

    private func decode(_ url: URL, isPrecomposed: Bool, reusing previous: Frame?) async -> Frame? {
        guard url.isFileURL, !Task.isCancelled,
              !["mp4", "mov", "m4v", "mkv", "webm"].contains(url.pathExtension.lowercased()) else { return nil }
        let work = Task.detached(priority: .utility) { () -> Frame? in
            // 重新激活时系统可能返回同一 URL；同路径替换文件仍需重读。
            var file = url
            file.removeAllCachedResourceValues()
            guard !Task.isCancelled,
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                  info.isRegularFile == true else { return nil }
            if let previous, previous.url == file, previous.isPrecomposed == isPrecomposed,
               let date = info.contentModificationDate, previous.modified == date,
               let size = info.fileSize, previous.byteCount == size {
                return previous
            }
            guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  CGImageSourceGetCount(source) > 0 else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelLimit
            ]
            guard !Task.isCancelled, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return Frame(url: file, modified: info.contentModificationDate, byteCount: info.fileSize,
                         isPrecomposed: isPrecomposed, image: image)
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}

private struct StudioWallpaper: View {
    private struct Snapshot {
        let request: StudioWallpaperRequest
        let frame: StudioWallpaperRequest.Frame
        let layout: CropLayout
        let pixels: CGSize
        let screenPoints: CGSize
    }

    @ObservedObject private var wallpaper = CurrentWallpaperService.shared
    @StateObject private var lockScreenObserver = StudioLockScreenPrefsObserver()
    @Environment(\.displayScale) private var scale
    @State private var screen: NSScreen?
    @State private var revision = 0
    @State private var loaded: Snapshot?

    private var request: StudioWallpaperRequest? {
        guard let screen else { return nil }
        let id = screen.wallpaperScreenIdentifier
        let managed = wallpaper.activeURL(for: id)
        // 同一视频的海报可能比播放状态晚一份快照到达；只响应本屏实际来源的变化。
        var poster: URL?
        if let managed, !LocalImageThumbnailCache.isRasterImageFile(managed),
           VideoWallpaperManager.shared.assignedVideoURL(for: screen)?.standardizedFileURL == managed.standardizedFileURL {
            poster = VideoWallpaperManager.shared.posterURL(for: screen)
        }
        let pixelLimit = min(3840, max(Int(1440 * scale), Int(max(screen.frame.width, screen.frame.height) * screen.backingScaleFactor)))
        return StudioWallpaperRequest(screenID: id, managed: managed, poster: poster,
                                      revision: revision &+ lockScreenObserver.revision,
                                      pixelLimit: pixelLimit)
    }

    var body: some View {
        let key = request
        Color.clear
            .background(StudioScreenProbe(screen: $screen))
            .overlay {
                if let loaded, let key, key.hasSameSource(as: loaded.request) {
                    StudioDesktopStrip(
                        image: loaded.frame.image,
                        pixels: loaded.pixels,
                        screenPoints: loaded.screenPoints,
                        layout: loaded.layout
                    )
                }
            }
            .clipped()
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)) { _ in
                loaded = nil
                revision &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in revision &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in revision &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: .sceneOfflineBakeThumbnailDidUpdate)) { _ in revision &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: .localMediaPosterDidUpdate)) { _ in revision &+= 1 }
            .task(id: key) { await refresh(key) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func refresh(_ key: StudioWallpaperRequest?) async {
        guard let key, let screen else { loaded = nil; return }
        let reusable = loaded?.request.screenID == key.screenID && loaded?.request.pixelLimit == key.pixelLimit
        let frame = await key.load(on: screen, reusing: reusable ? loaded?.frame : nil)
        guard !Task.isCancelled, key == request else { return }
        guard let frame else { loaded = nil; return }

        let screenPoints = screen.frame.size
        let pixels = CGSize(width: screenPoints.width * screen.backingScaleFactor,
                            height: screenPoints.height * screen.backingScaleFactor)
        let source = CGSize(width: frame.image.width, height: frame.image.height)
        let layout: CropLayout
        if frame.isPrecomposed {
            // 预合成锁屏帧已包含该屏的裁切与黑边，避免重复套用显示器裁剪设置。
            layout = CropLayoutEngine.compute(wallpaperSize: source, screenSize: pixels, settings: .defaultSettings)
        } else if key.managed != nil {
            // 裁剪由菜单栏 Helper 写入；返回工坊时即使位图没变，也要更新当前显示器的取景。
            let saved = await Task.detached(priority: .utility) {
                UInt32(key.screenID).flatMap { DisplayCropSettingsStore.readSharedCropPrefs()[$0] }
            }.value
            let settings = saved ?? DisplayCropSettingsStore.shared.settings(for: screen)
            layout = CropLayoutEngine.compute(wallpaperSize: source, screenSize: pixels, settings: settings)
        } else {
            layout = StudioDesktopStrip.systemLayout(source: source, pixels: pixels,
                options: NSWorkspace.shared.desktopImageOptions(for: screen))
        }
        guard !Task.isCancelled, key == request else { return }
        loaded = Snapshot(request: key, frame: frame, layout: layout, pixels: pixels, screenPoints: screenPoints)
    }
}

/// 先按真实桌面排版，再按 1:1 屏幕点比例居中截取实际底部 Dock 区域。只绘制横幅，不创建全屏位图。
private struct StudioDesktopStrip: View {
    let image: CGImage
    let pixels: CGSize
    let screenPoints: CGSize
    let layout: CropLayout

    static func systemLayout(source: CGSize, pixels: CGSize,
                             options: [NSWorkspace.DesktopImageOptionKey: Any]?) -> CropLayout {
        var settings = DisplayCropSettings.defaultSettings
        if let options, (options[.allowClipping] as? NSNumber)?.boolValue != true { settings.displayMode = .fit }
        var layout = CropLayoutEngine.compute(wallpaperSize: source, screenSize: pixels, settings: settings)
        if (options?[.imageScaling] as? NSNumber)?.uintValue == NSImageScaling.scaleAxesIndependently.rawValue {
            layout.wallpaperCropRect = .full
        }
        if let color = options?[.fillColor] as? NSColor { layout.letterboxColor = color.cgColor }
        return layout
    }

    var body: some View {
        if let desktop = WallpaperPresentationLayerTree.geometry(for: layout, in: CGRect(origin: .zero, size: pixels)) {
            Canvas { context, size in
                // 桌面图层以左下为原点，Canvas 以左上为原点。翻转矩形位置，图像本身保持正向。
                // 按真实桌面 1:1 点比例还原，再居中贴齐底部，呈现实际桌面底部 Dock 处的画面；横幅宽于屏幕时才放大铺满。
                let realDesktopScale = (pixels.width > 0 && screenPoints.width > 0)
                    ? (screenPoints.width / pixels.width)
                    : 0
                let scale = max(realDesktopScale, size.width / pixels.width, size.height / pixels.height)
                let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                    tx: (size.width - pixels.width * scale) / 2, ty: size.height)
                context.clip(to: Path(desktop.viewport.applying(transform)))
                context.draw(Image(decorative: image, scale: 1), in: desktop.sourceFrame.applying(transform))
            }
            .background(Color(cgColor: layout.letterboxColor))
        }
    }
}

// MARK: - 桌面 Dock 实景预览

/// 异步回调只更新所属格子的低清位图，不能覆盖后来进入的候选。
@MainActor @Observable
final class StudioArtwork {
    var image: NSImage?
}

@MainActor @Observable
final class StudioDockTrial {
    private var active: (appID: String, artwork: StudioArtwork)?
    @ObservationIgnored private(set) var visibleID: String?
    let reveal = PassthroughSubject<String, Never>()

    func setVisible(_ visible: Bool, for appID: String) {
        if visible { visibleID = appID }
        else if visibleID == appID { visibleID = nil }
    }

    func begin(_ artwork: StudioArtwork, for appID: String) {
        guard active?.artwork !== artwork || active?.appID != appID else { return }
        if visibleID != appID && active?.appID != appID { reveal.send(appID) }
        active = (appID, artwork)
    }

    func end(_ artwork: StudioArtwork) {
        if active?.artwork === artwork { reset() }
    }

    func reset() {
        if active != nil { active = nil }
    }

    func image(for appID: String) -> NSImage? {
        guard let active, active.appID == appID else { return nil }
        return active.artwork.image
    }
}

enum StudioDockLayout {
    static func apps(dock: [LocalAppTarget], selected: LocalAppTarget?, batch: [BatchIconPlanItem]?) -> [LocalAppTarget] {
        if let batch {
            let choices = batch.filter(\.isSelected).map(\.app)
            return choices.isEmpty ? dock : choices
        }
        // 预览位不写回应用列表或真实 Dock。空 Dock 也只展示当前目标。
        if let selected, !dock.contains(where: { $0.id == selected.id }) {
            return [selected] + dock
        }
        return dock
    }

    static func height(window: CGFloat, batch: Bool) -> CGFloat {
        min(batch ? 182 : 298, max(136, window * 0.42 - 118))
    }
}

struct IconStudioDockPreviewBar: View {
    @ObservedObject var viewModel: IconStudioViewModel
    let isVisible: Bool
    var isBatchPreviewMode = false
    var trial: StudioDockTrial? = nil

    @Environment(\.arcIsLightMode) private var isLightMode
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var previewModeNamespace

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(t("iconStudio.dockPreview.title"), systemImage: "desktopcomputer")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(.regularMaterial, in: Capsule())
                Spacer()
                if isBatchPreviewMode { batchPreviewModeSwitch }
            }
            Spacer(minLength: 4)
            dockShowcaseStrip
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .containerRelativeFrame(.vertical) { length, _ in
            StudioDockLayout.height(window: length, batch: isBatchPreviewMode)
        }
        .background {
            LinearGradient(colors: isLightMode
                           ? [Color(hex: "DAE9FC"), Color(hex: "A3D4E3"), Color(hex: "86AADD")]
                           : [Color(hex: "293850"), Color(hex: "284662"), Color(hex: "282C47")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay { if isVisible { StudioWallpaper() } }
        }
        .clipShape(.rect(cornerRadius: 18))
    }

    private var batchPreviewModeSwitch: some View {
        HStack(spacing: 2) {
            compareButton(t("iconStudio.batch.compareOriginal"), showNew: false)
            compareButton(t("iconStudio.batch.previewNew"), showNew: true)
        }
        .padding(3)
        .background(.regularMaterial, in: Capsule())
        .animation(reduceMotion ? nil : AppFluidMotion.hoverEase, value: viewModel.previewBatchOnDock)
    }

    private func compareButton(_ title: String, showNew: Bool) -> some View {
        let active = viewModel.previewBatchOnDock == showNew
        return Button {
            if !active { viewModel.previewBatchOnDock = showNew }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? AnyShapeStyle(IconStudioAccentForeground(tint: .accentColor)) : AnyShapeStyle(Color.primary))
                .padding(.horizontal, 10).frame(height: 24)
                .background {
                    if active {
                        Capsule().fill(Color.accentColor)
                            .matchedGeometryEffect(id: "dockBatchPreviewPill", in: previewModeNamespace)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private var dockShowcaseStrip: some View {
        let batch = isBatchPreviewMode ? viewModel.batchItems : nil
        let apps = StudioDockLayout.apps(dock: viewModel.dockApps, selected: viewModel.selectedApp, batch: batch)
        let selection = isBatchPreviewMode ? nil : viewModel.selectedAppID
        let previews = viewModel.previewBatchOnDock ? batch : nil
        let plans = Dictionary((previews ?? []).lazy.filter(\.isSelected).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if !apps.isEmpty {
            GeometryReader { geometry in
                let contentWidth = CGFloat(apps.count) * 68 + 16
                let width = min(geometry.size.width, contentWidth)
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 0) {
                            ForEach(apps) { app in
                                let plan = plans[app.id]
                                DockPreviewItemView(
                                    app: app,
                                    appIcon: viewModel.iconImage(for: app),
                                    previewLocalURL: plan?.localPackImageURL,
                                    previewRemoteURL: plan?.activeCandidate?.lowResPngURL,
                                    isSelected: selection == app.id,
                                    trial: selection == app.id ? trial : nil,
                                    onSelect: isBatchPreviewMode ? nil : { viewModel.selectApp(app) }
                                )
                                .equatable()
                                .id(app.id)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .background {
                        if let trial, width < contentWidth {
                            // 用户手动滚走后再次试换，仅在目标已滚出视口时挪到可见范围。
                            Color.clear.onReceive(trial.reveal) { appID in
                                if appID == selection { reader.scrollTo(appID) }
                            }
                        }
                    }
                    .onChange(of: selection, initial: true) { old, appID in
                        guard width < contentWidth, let appID else { return }
                        // 初次定位居中，点可见图标时不再把整条 Dock 拉到指针下方。
                        reader.scrollTo(appID, anchor: old == appID ? .center : nil)
                    }
                    .onChange(of: width) {
                        if width < contentWidth, let selection, trial?.visibleID != selection {
                            reader.scrollTo(selection)
                        }
                    }
                }
                .frame(width: width, height: 76)
                .clipShape(.rect(cornerRadius: 24))
                .background { dockMaterial }
                .frame(maxWidth: .infinity)
            }
            .frame(height: 76)
        }
    }

    @ViewBuilder
    private var dockMaterial: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        if reduceTransparency {
            shape.fill(isLightMode ? Color(hex: "E7EFF8") : Color(hex: "292F39"))
        } else if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(.thinMaterial)
                .overlay(shape.strokeBorder(.white.opacity(0.4), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.13), radius: 8, y: 3)
        }
    }
}

private struct DockPreviewItemView: View, @MainActor Equatable {
    let app: LocalAppTarget
    let appIcon: NSImage
    let previewLocalURL: URL?
    let previewRemoteURL: URL?
    let isSelected: Bool
    let trial: StudioDockTrial?
    let onSelect: (() -> Void)?

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor static func == (lhs: DockPreviewItemView, rhs: DockPreviewItemView) -> Bool {
        lhs.app == rhs.app && lhs.appIcon === rhs.appIcon
            && lhs.previewLocalURL == rhs.previewLocalURL && lhs.previewRemoteURL == rhs.previewRemoteURL
            && lhs.isSelected == rhs.isSelected && lhs.trial === rhs.trial
            && (lhs.onSelect == nil) == (rhs.onSelect == nil)
    }

    var body: some View {
        Group {
            if let onSelect {
                Button(action: onSelect) { iconWithIndicator }
                    .buttonStyle(.plain)
            } else {
                iconWithIndicator.accessibilityElement(children: .ignore)
            }
        }
        .accessibilityLabel(app.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(app.name)
        .background {
            // 仅选中项监听是否完整可见，不逐帧发布滚动坐标或观察每个图标。
            if let trial {
                Color.clear
                    .onGeometryChange(for: Bool.self) { proxy in
                        guard let viewport = proxy.bounds(of: .scrollView(axis: .horizontal)) else { return false }
                        return viewport.minX <= 0.5 && viewport.maxX >= proxy.size.width - 0.5
                    } action: { visible in
                        trial.setVisible(visible, for: app.id)
                    }
                    .onDisappear { trial.setVisible(false, for: app.id) }
            }
        }
        .onHover { isHovered = $0 && !reduceMotion }
    }

    private var iconWithIndicator: some View {
        VStack(spacing: 2) {
            iconView
                .frame(width: 54, height: 54)
                .shadow(color: .black.opacity(0.16), radius: 1.8, y: 1)
                .animation(reduceMotion ? nil : AppFluidMotion.cardHoverEase) { icon in
                    icon.scaleEffect(isHovered && !reduceMotion ? 1.08 : 1)
                }
            Capsule()
                .fill(isSelected ? Color.primary : (app.isRunning ? Color.primary.opacity(0.65) : .clear))
                .frame(width: isSelected ? 14 : 4, height: 3.5)
        }
        .frame(width: 68, height: 76)
        .contentShape(Rectangle())
    }

    private var originalIcon: some View {
        Image(nsImage: appIcon).resizable().scaledToFit()
    }

    @ViewBuilder
    private var iconView: some View {
        if let image = trial?.image(for: app.id) {
            Image(nsImage: image).resizable().scaledToFit()
        } else if let local = previewLocalURL {
            IconStudioFileIconImage(url: local, maxPixel: 128).id(local)
        } else if let remote = previewRemoteURL {
            KFImage(remote)
                .setProcessor(IconStudioImageProcessors.dockAndBatch)
                .placeholder { originalIcon }
                .resizable().scaledToFit()
                .id(remote)
        } else {
            originalIcon
        }
    }
}
