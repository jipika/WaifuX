import Foundation

struct MediaListPage: Equatable {
    let items: [MediaItem]
    let nextPagePath: String?
    let sectionTitle: String
}

struct MediaDownloadOption: Identifiable, Codable, Hashable {
    let id: String
    let label: String
    let fileSizeLabel: String
    let detailText: String
    let remoteURL: URL

    init(label: String, fileSizeLabel: String, detailText: String, remoteURL: URL) {
        self.label = label
        self.fileSizeLabel = fileSizeLabel
        self.detailText = detailText
        self.remoteURL = remoteURL
        self.id = "\(label.lowercased())|\(remoteURL.absoluteString)"
    }
}

// MARK: - MediaDownloadOption 扩展
extension MediaDownloadOption {
    /// 分辨率文本（从 detailText 中提取）
    var resolutionText: String {
        // 从 detailText 中提取分辨率部分（格式如 "3840x2160 mp4"）
        let components = detailText.components(separatedBy: " ")
        return components.first ?? detailText
    }

    /// 文件大小文本
    var fileSizeText: String {
        fileSizeLabel
    }

    var qualityRank: Int {
        let normalizedLabel = label.uppercased()
        let normalizedResolution = resolutionText.uppercased()

        if normalizedLabel.contains("8K") || normalizedResolution.contains("7680") {
            return 5
        }
        if normalizedLabel.contains("5K") || normalizedResolution.contains("5120") {
            return 4
        }
        if normalizedLabel.contains("4K") || normalizedResolution.contains("3840") {
            return 4
        }
        if normalizedLabel.contains("2K") || normalizedLabel.contains("ULTRAWIDE")
            || normalizedResolution.contains("2560") || normalizedResolution.contains("3440") {
            return 3
        }
        if normalizedLabel.contains("HD") || normalizedResolution.contains("1920") {
            return 2
        }
        if normalizedResolution.contains("1280") {
            return 1
        }
        return 0
    }

    var fileSizeMegabytes: Double {
        let normalized = fileSizeLabel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")

        let numericPart = normalized.replacingOccurrences(of: #"[^0-9\.]+"#, with: "", options: .regularExpression)
        guard let value = Double(numericPart) else { return 0 }

        if normalized.contains("gb") {
            return value * 1024
        }
        if normalized.contains("kb") {
            return value / 1024
        }
        return value
    }
}

struct MediaItem: Identifiable, Codable, Hashable {
    let id: String
    let slug: String
    var title: String
    var customTitle: String? = nil
    var pageURL: URL
    let thumbnailURL: URL
    let resolutionLabel: String
    let collectionTitle: String?
    let summary: String?
    var previewVideoURL: URL?
    /// 主 preview 源播放失败时的回退源（动态桌面：`00_preview` 轻量预览片 → 原片）。
    /// 只有"候选成对出现"的来源才填；其它来源保持 nil。
    var previewVideoFallbackURL: URL?
    let posterURL: URL?
    let tags: [String]
    let exactResolution: String?
    let durationSeconds: Double?
    let downloadOptions: [MediaDownloadOption]
    let sourceName: String
    let isAnimatedImage: Bool?

    // Workshop-specific metadata (optional)
    let subscriptionCount: Int?
    let favoriteCount: Int?
    let viewCount: Int?
    let ratingScore: Double?
    let authorName: String?
    /// Steam 64位数字 ID（用于构造作者 Workshop 页面 URL）
    let authorSteamID: String?
    /// 作者头像 URL
    let authorAvatarURL: URL?
    let fileSize: Int64?
    let createdAt: Date?
    let updatedAt: Date?

    init(
        slug: String,
        title: String,
        pageURL: URL,
        thumbnailURL: URL,
        resolutionLabel: String,
        collectionTitle: String?,
        summary: String? = nil,
        previewVideoURL: URL? = nil,
        previewVideoFallbackURL: URL? = nil,
        posterURL: URL? = nil,
        tags: [String] = [],
        exactResolution: String? = nil,
        durationSeconds: Double? = nil,
        downloadOptions: [MediaDownloadOption] = [],
        sourceName: String = "MotionBGs",
        isAnimatedImage: Bool? = nil,
        subscriptionCount: Int? = nil,
        favoriteCount: Int? = nil,
        viewCount: Int? = nil,
        ratingScore: Double? = nil,
        authorName: String? = nil,
        authorSteamID: String? = nil,
        authorAvatarURL: URL? = nil,
        fileSize: Int64? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        customTitle: String? = nil
    ) {
        self.id = slug
        self.slug = slug
        self.title = title
        self.customTitle = customTitle
        self.pageURL = pageURL
        self.thumbnailURL = thumbnailURL
        self.resolutionLabel = resolutionLabel
        self.collectionTitle = collectionTitle
        self.summary = summary
        self.previewVideoURL = previewVideoURL
        self.previewVideoFallbackURL = previewVideoFallbackURL
        self.posterURL = posterURL
        self.tags = tags
        self.exactResolution = exactResolution
        self.durationSeconds = durationSeconds
        self.downloadOptions = downloadOptions
        self.sourceName = sourceName
        self.isAnimatedImage = isAnimatedImage
        self.subscriptionCount = subscriptionCount
        self.favoriteCount = favoriteCount
        self.viewCount = viewCount
        self.ratingScore = ratingScore
        self.authorName = authorName
        self.authorSteamID = authorSteamID
        self.authorAvatarURL = authorAvatarURL
        self.fileSize = fileSize
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var displayTitle: String {
        if let custom = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return title
    }

    func applyingCustomTitle(_ newTitle: String) -> MediaItem {
        var copy = self
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            copy.customTitle = trimmed
            copy.title = trimmed
        }
        return copy
    }

    var primaryBadgeText: String {
        exactResolution ?? resolutionLabel
    }

    var secondaryBadgeText: String {
        if let durationLabel {
            return durationLabel
        }
        return downloadOptions.isEmpty ? sourceName : String(format: LocalizationService.shared.t("%@ 个下载"), String(describing: downloadOptions.count))
    }

    var subtitle: String {
        if let firstTag = tags.first {
            return firstTag
        }
        if let collectionTitle, !collectionTitle.isEmpty {
            return collectionTitle
        }
        return sourceName
    }

    var durationLabel: String? {
        guard let durationSeconds else { return nil }

        let totalSeconds = Int(durationSeconds.rounded())
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var qualityRank: Int {
        let normalized = resolutionLabel.uppercased()
        if normalized.contains("4K") {
            return 3
        }
        if normalized.contains("HD") {
            return 2
        }
        if normalized.contains("MOBILE") {
            return 1
        }
        return 0
    }
}

// MARK: - MediaItem 扩展属性（用于 UI 展示）
extension MediaItem {
    // URL 值（用于兼容 Optional URL 解包）
    var pageURLValue: URL { pageURL }
    var thumbnailURLValue: URL { thumbnailURL }
    var posterURLValue: URL? { posterURL }
    var previewVideoURLValue: URL? { previewVideoURL }

    // 主要标签文本
    var primaryTagText: String {
        tags.first ?? collectionTitle ?? sourceName
    }

    // 来源文本
    var sourceText: String {
        sourceName
    }

    // 分类名称（用于 moewalls 的 tag 分类）
    var categoryName: String? {
        collectionTitle
    }

    // 格式文本（分辨率标签）
    var formatText: String {
        primaryBadgeText
    }

    // 媒体类型
    var kind: String {
        // 如果有预览视频，标记为 live_wallpaper
        previewVideoURL != nil ? "live_wallpaper" : "static"
    }

    /// 列表/详情封面图 URL（与 UI 一致：海报优先，否则缩略图）。GIF 动效判断与加载都应基于该 URL。
    var coverImageURL: URL {
        posterURL ?? thumbnailURL
    }

    var isGIF: Bool {
        func urlLooksLikeGIF(_ url: URL) -> Bool {
            let str = url.absoluteString.lowercased()
            return str.hasSuffix(".gif")
                || str.contains(".gif?")
                || str.contains(".gif&")
                || url.pathExtension.lowercased() == "gif"
                // Steam CDN 等可能在查询串里标明 GIF，路径无 .gif 后缀
                || str.contains("format=gif")
                || str.contains("output-format=gif")
        }
        return urlLooksLikeGIF(coverImageURL)
    }

    /// 优先使用抓取时探测的 isAnimatedImage；若未探测则回退到 URL 推断。
    var shouldRenderThumbnailAsAnimatedImage: Bool {
        isAnimatedImage ?? isGIF
    }

    // 上传日期（用于详情页展示）
    var uploadDate: String? {
        // 可以从 slug 或其他元数据解析，暂时返回 nil
        nil
    }

    // 是否有详细数据（用于判断是否加载详情）
    var hasDetailPayload: Bool {
        // 如果有下载选项或预览视频，说明已经有详细数据
        !downloadOptions.isEmpty || previewVideoURL != nil
    }

    /// Merges persisted fields absent from a newer, sparse representation.
    ///
    /// Feed refreshes and local/bake lifecycle updates can describe the same
    /// item with less metadata. Persisted Workshop details must not be erased
    /// by those partial payloads.
    func preservingPersistedMetadata(from existing: MediaItem) -> MediaItem {
        guard id == existing.id else { return self }

        let incomingSourceIsGeneric = Self.isGenericLocalSource(sourceName)
        let existingSourceIsGeneric = Self.isGenericLocalSource(existing.sourceName)
        let resolvedSourceName = incomingSourceIsGeneric && !existingSourceIsGeneric
            ? existing.sourceName
            : sourceName
        let resolvedPageURL = pageURL.isFileURL && !existing.pageURL.isFileURL
            ? existing.pageURL
            : pageURL
        let incomingCustom = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingCustom = existing.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCustomTitle: String? = {
            if let incomingCustom, !incomingCustom.isEmpty {
                return incomingCustom
            }
            if let existingCustom, !existingCustom.isEmpty {
                return existingCustom
            }
            return nil
        }()
        let resolvedTitle = resolvedCustomTitle ?? title

        return MediaItem(
            slug: slug,
            title: resolvedTitle,
            pageURL: resolvedPageURL,
            thumbnailURL: thumbnailURL,
            resolutionLabel: resolutionLabel,
            collectionTitle: collectionTitle ?? existing.collectionTitle,
            summary: summary ?? existing.summary,
            previewVideoURL: previewVideoURL ?? existing.previewVideoURL,
            previewVideoFallbackURL: previewVideoFallbackURL ?? existing.previewVideoFallbackURL,
            posterURL: posterURL ?? existing.posterURL,
            tags: tags.isEmpty ? existing.tags : tags,
            exactResolution: exactResolution ?? existing.exactResolution,
            durationSeconds: durationSeconds ?? existing.durationSeconds,
            downloadOptions: downloadOptions.isEmpty ? existing.downloadOptions : downloadOptions,
            sourceName: resolvedSourceName,
            isAnimatedImage: isAnimatedImage ?? existing.isAnimatedImage,
            subscriptionCount: subscriptionCount ?? existing.subscriptionCount,
            favoriteCount: favoriteCount ?? existing.favoriteCount,
            viewCount: viewCount ?? existing.viewCount,
            ratingScore: ratingScore ?? existing.ratingScore,
            authorName: Self.meaningful(authorName) ?? Self.meaningful(existing.authorName),
            authorSteamID: Self.meaningful(authorSteamID) ?? Self.meaningful(existing.authorSteamID),
            authorAvatarURL: authorAvatarURL ?? existing.authorAvatarURL,
            fileSize: fileSize ?? existing.fileSize,
            createdAt: createdAt ?? existing.createdAt,
            updatedAt: updatedAt ?? existing.updatedAt,
            customTitle: resolvedCustomTitle
        )
    }

    /// 从 `exactResolution` 或 `resolutionLabel` 解析是否为竖屏（如 "1080x1920" → true）；无法判断时返回 nil
    var isPortrait: Bool? {
        // 优先使用 exactResolution
        let resolutionSource = exactResolution ?? resolutionLabel
        let trimmed = resolutionSource
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "X", with: "x")
        let parts = trimmed.split(separator: "x")
        guard parts.count == 2,
              let w = Double(parts[0]),
              let h = Double(parts[1]),
              h > 0 else { return nil }
        return h > w
    }

    private static func meaningful(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              value.caseInsensitiveCompare("unknown") != .orderedSame else {
            return nil
        }
        return value
    }

    private static func isGenericLocalSource(_ sourceName: String) -> Bool {
        let normalized = sourceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty
            || normalized == "local"
            || normalized == "本地"
            || normalized == "ローカル"
    }
}

// MARK: - MediaDownloadRecord
struct MediaFavoriteRecord: Identifiable, Codable, Hashable {
    let id: String
    var item: MediaItem
    var metadata: SyncMetadata
    var folderID: String?

    init(item: MediaItem, metadata: SyncMetadata? = nil, folderID: String? = nil) {
        self.id = item.id
        self.item = item
        self.metadata = metadata ?? SyncMetadata(
            recordID: "media.favorite.\(item.id)",
            entityType: "media.favorite"
        )
        self.folderID = folderID
    }

    var isActive: Bool {
        !metadata.isDeleted
    }

    enum CodingKeys: String, CodingKey {
        case id, item, metadata, folderID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        item = try container.decode(MediaItem.self, forKey: .item)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? item.id
        metadata = try container.decodeIfPresent(SyncMetadata.self, forKey: .metadata)
            ?? SyncMetadata(recordID: "media.favorite.\(item.id)", entityType: "media.favorite")
        folderID = try container.decodeIfPresent(String.self, forKey: .folderID)
    }
}

/// Scene / Web 离线烘焙产物（H.264/HEVC MP4）；与 `SceneBakeEligibilitySnapshot.analysisId` 对齐便于缓存失效
struct SceneBakeArtifact: Codable, Hashable, Sendable {
    var analysisId: UUID
    var videoPath: String
    var width: Int
    var height: Int
    var fps: Int
    var durationSeconds: Double
    var bakedAt: Date
    var renderer: SceneBakeRenderer?
    /// 若该产物属于多时段烘焙变体，记录变体 ID（例如 `day` / `night` / `dawn` / `dusk`）。
    var timeVariantID: String?
    /// 若该产物由 `--override-time` 生成，记录采样时刻（当天分钟数 `0..<1440`）。
    var sampleMinuteOfDay: Int?
}

struct MediaDownloadRecord: Identifiable, Codable, Hashable {
    let id: String
    var item: MediaItem
    var localFilePath: String
    var downloadedAt: Date
    var metadata: SyncMetadata
    var folderID: String?
    /// Workshop scene 离线烘焙资格（下载入库后异步写入；`analysisId` 用于后续缓存键）
    var sceneBakeEligibility: SceneBakeEligibilitySnapshot?
    /// 已成功烘焙的循环视频路径（与下载库 `DownloadPathManager.rootFolderURL` 下同级的 `SceneBakes/...`；默认即 Application Support 下 WaifuX）；与 eligibility 的 analysisId 一致时视为命中缓存。
    /// 当启用时间多变体（`timeBakeBundle`）时，此字段作为当前活跃变体的兼容镜像指针，绝不覆盖其它变体文件。
    var sceneBakeArtifact: SceneBakeArtifact?
    /// 时间感知多变体烘焙包（一个壁纸按昼夜/时段独立保存多份 MP4 与抽帧，由调度器智能切换）。
    var timeBakeBundle: TimeBakeBundle?
    /// 是否已完成 crossfade 循环预处理（替换原始文件后标记为 true）
    var isLooped: Bool?

    init(
        item: MediaItem,
        localFilePath: String,
        downloadedAt: Date = .now,
        metadata: SyncMetadata? = nil,
        folderID: String? = nil,
        sceneBakeEligibility: SceneBakeEligibilitySnapshot? = nil,
        sceneBakeArtifact: SceneBakeArtifact? = nil,
        timeBakeBundle: TimeBakeBundle? = nil,
        isLooped: Bool? = nil
    ) {
        self.id = item.id
        self.item = item
        self.localFilePath = localFilePath
        self.downloadedAt = downloadedAt
        self.metadata = metadata ?? SyncMetadata(
            recordID: "media.download.\(item.id)",
            entityType: "media.download"
        )
        self.folderID = folderID
        self.sceneBakeEligibility = sceneBakeEligibility
        self.sceneBakeArtifact = sceneBakeArtifact
        self.timeBakeBundle = timeBakeBundle
        self.isLooped = isLooped
    }

    var localFileURL: URL {
        URL(fileURLWithPath: localFilePath)
    }

    /// A Workshop download may be registered at either its outer download root or its nested content root.
    /// Treat those representations as the same source so applying it does not re-register the download.
    func hasSameLocalContent(as candidateURL: URL) -> Bool {
        // 字符串标准化一次即可；避免两次 standardizedFileURL.path 的 Foundation 重解析
        let recordedPath = (localFilePath as NSString).standardizingPath
        let candidatePath = (candidateURL.path as NSString).standardizingPath
        if recordedPath == candidatePath { return true }

        guard item.id.hasPrefix("workshop_") else { return false }

        let workshopID = String(item.id.dropFirst("workshop_".count))
        let recordedComponents = (recordedPath as NSString).pathComponents
        let candidateComponents = (candidatePath as NSString).pathComponents

        let recordedRootParent = Self.workshopRootParentPath(
            in: recordedComponents,
            itemID: item.id,
            workshopID: workshopID
        )
        let candidateRootParent = Self.workshopRootParentPath(
            in: candidateComponents,
            itemID: item.id,
            workshopID: workshopID
        )

        // 同一 Workshop 下载树（含重命名后的 `标题 [<id>]` 与旧 `workshop_<id>`）：
        // 根目录、重命名目录与内部 content 目录视为同一来源
        if let recordedRootParent, let candidateRootParent, recordedRootParent == candidateRootParent {
            return true
        }

        if recordedRootParent != nil, candidateRootParent != nil {
            // 一方是另一方的路径前缀（按组件边界，避免 workshop_12 vs workshop_123 误匹配）
            if Self.isPathPrefix(recordedPath, of: candidatePath)
                || Self.isPathPrefix(candidatePath, of: recordedPath) {
                return true
            }
            // 都落到 .../431960/<id> 或其子路径
            if let rRoot = Self.workshopContentRootPath(in: recordedComponents, workshopID: workshopID),
               let cRoot = Self.workshopContentRootPath(in: candidateComponents, workshopID: workshopID),
               rRoot == cRoot {
                return true
            }
        }

        let recordedContentURL = WorkshopService.canonicalWorkshopContentURL(
            for: workshopID,
            startingAt: URL(fileURLWithPath: recordedPath)
        )
        let candidateContentURL = WorkshopService.canonicalWorkshopContentURL(
            for: workshopID,
            startingAt: URL(fileURLWithPath: candidatePath)
        )
        return (recordedContentURL.path as NSString).standardizingPath
            == (candidateContentURL.path as NSString).standardizingPath
    }

    /// 从 pathComponents 定位匹配当前 Workshop ID 的外层目录（如 `workshop_<id>` 或 `标题 [<id>]`）并返回其父目录路径。
    private static func workshopRootParentPath(
        in components: [String],
        itemID: String,
        workshopID: String
    ) -> String? {
        for (index, component) in components.enumerated() {
            if WorkshopPathIdentity.folderName(component, matchesItemID: itemID)
                || WorkshopPathIdentity.extractWorkshopSlug(fromFolderName: component) == workshopID {
                guard index > 0 else { return "/" }
                return NSString.path(withComponents: Array(components.prefix(index)))
            }
        }
        return nil
    }

    /// parent 是否为 child 的目录前缀（组件边界）。
    private static func isPathPrefix(_ parent: String, of child: String) -> Bool {
        if parent == child { return true }
        let prefix = parent.hasSuffix("/") ? parent : parent + "/"
        return child.hasPrefix(prefix)
    }

    /// 从 pathComponents 抽出 `.../steamapps/workshop/content/431960/<id>` 根路径。
    private static func workshopContentRootPath(in components: [String], workshopID: String) -> String? {
        guard components.count >= 5 else { return nil }
        for i in 0..<(components.count - 4) {
            if components[i] == "steamapps",
               components[i + 1] == "workshop",
               components[i + 2] == "content",
               components[i + 3] == "431960",
               components[i + 4] == workshopID {
                return NSString.path(withComponents: Array(components.prefix(i + 5)))
            }
        }
        return nil
    }

    /// 解析后的视频文件 URL：优先当前时段激活/可用烘焙产物，其次目录内视频文件，最后原始路径
    var resolvedVideoFileURL: URL? {
        if let artifact = resolvedActiveBakeArtifact(at: .now) {
            return URL(fileURLWithPath: artifact.videoPath)
        }
        // 解析目录→视频文件（壁纸引擎源）
        let local = localFileURL
        if FileManager.default.fileExists(atPath: local.path) {
            return MediaItem.resolveLocalVideoFile(from: local) ?? local
        }
        return nil
    }

    /// 详情预览严格跟随点选。仅有静帧的时段不能被其它时段的 MP4 抢占。
    var previewTimeVariant: TimeBakeVariant? {
        guard let bundle = timeBakeBundle, bundle.isEnabledAndActive else { return nil }
        return bundle.targetVariant(at: .now)
    }

    /// 按当前时间解析生效的烘焙视频产物（零覆盖多变体优先，未启用或无变体时回落至 `sceneBakeArtifact`）。
    func resolvedActiveBakeArtifact(at date: Date = .now, calendar: Calendar = .current) -> SceneBakeArtifact? {
        if let bundle = timeBakeBundle, bundle.isEnabledAndActive {
            if let playable = bundle.resolvedPlayableVariant(at: date, calendar: calendar, isPlayable: { variant in
                guard let art = variant.artifact else { return false }
                return SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: art.videoPath))
            }), let art = playable.artifact {
                return art
            }
        }
        if let artifact = sceneBakeArtifact,
           SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: artifact.videoPath)) {
            return artifact
        }
        return nil
    }

    /// 返回该记录下所有应受保护的烘焙 MP4 路径（含多变体包与主指针），供零覆盖清理与迁移使用。
    var allProtectedBakeArtifactURLs: Set<URL> {
        var urls = timeBakeBundle?.allArtifactURLs ?? []
        if let path = sceneBakeArtifact?.videoPath, !path.isEmpty {
            urls.insert(URL(fileURLWithPath: path).standardizedFileURL)
        }
        return urls
    }

    /// 按当前时间解析生效的多变体抽帧封面（用于静态 Scene 与关闭自动烘焙时的实时抽帧模式）。
    func resolvedActiveTimeVariantPosterURL(at date: Date = .now, calendar: Calendar = .current) -> URL? {
        guard let bundle = timeBakeBundle, bundle.isEnabledAndActive else { return nil }
        guard let playable = bundle.resolvedPlayableVariant(at: date, calendar: calendar, isPlayable: { variant in
            guard let path = variant.posterPath, !path.isEmpty else { return false }
            return FileManager.default.fileExists(atPath: path)
        }),
        let posterPath = playable.posterPath,
        !posterPath.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: posterPath)
    }

    /// 当前时间命中的变体 ID（未启用多变体时为 `nil`）。
    func resolvedActiveTimeVariantID(at date: Date = .now, calendar: Calendar = .current) -> String? {
        guard let bundle = timeBakeBundle, bundle.isEnabledAndActive else { return nil }
        if let playable = bundle.resolvedPlayableVariant(at: date, calendar: calendar, isPlayable: { variant in
            if let art = variant.artifact,
               SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: art.videoPath)) {
                return true
            }
            if let path = variant.posterPath, !path.isEmpty {
                return FileManager.default.fileExists(atPath: path)
            }
            return false
        }) {
            return playable.id
        }
        return bundle.activeVariantID ?? bundle.targetVariant(at: date, calendar: calendar)?.id
    }

    var isActive: Bool {
        !metadata.isDeleted
    }

    enum CodingKeys: String, CodingKey {
        case id, item, localFilePath, downloadedAt, metadata, folderID, sceneBakeEligibility, sceneBakeArtifact, timeBakeBundle, isLooped
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        item = try container.decode(MediaItem.self, forKey: .item)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? item.id
        localFilePath = try container.decode(String.self, forKey: .localFilePath)
        downloadedAt = try container.decodeIfPresent(Date.self, forKey: .downloadedAt) ?? .now
        metadata = try container.decodeIfPresent(SyncMetadata.self, forKey: .metadata)
            ?? SyncMetadata(recordID: "media.download.\(item.id)", entityType: "media.download")
        folderID = try container.decodeIfPresent(String.self, forKey: .folderID)
        sceneBakeEligibility = try container.decodeIfPresent(
            SceneBakeEligibilitySnapshot.self,
            forKey: .sceneBakeEligibility
        )
        sceneBakeArtifact = try container.decodeIfPresent(SceneBakeArtifact.self, forKey: .sceneBakeArtifact)
        timeBakeBundle = try container.decodeIfPresent(TimeBakeBundle.self, forKey: .timeBakeBundle)
        isLooped = try container.decodeIfPresent(Bool.self, forKey: .isLooped)
    }
}
