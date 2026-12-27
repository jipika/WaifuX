import Foundation

// MARK: - VSThemes 数据源服务（方案 B′）

/// 列表/搜索/详情经 `VSThemesWebFetcher`（WKWebView 会话）解析；
/// 下载经签名直链交 URLSession，解包落 `workshop_{id}` 库布局。
actor VSThemesService {
    static let shared = VSThemesService()

    static let sourceName = "VSThemes"
    static let itemPrefix = "workshop_"
    static let mobileItemPrefix = "vsthemes_mobile_"

    enum ServiceError: Error, LocalizedError {
        case missingWorkshopID
        case emptyList
        case queryTooShort

        var errorDescription: String? {
            switch self {
            case .missingWorkshopID: return LocalizationService.shared.t("VSThemes 详情页未提供 Workshop id")
            case .emptyList: return LocalizationService.shared.t("VSThemes 列表为空")
            case .queryTooShort: return LocalizationService.shared.t("搜索词至少 3 个字符")
            }
        }
    }

    struct ListPage: Sendable {
        let items: [MediaItem]
        let nextPage: Int?
        let nextPageURL: URL?

        init(items: [MediaItem], nextPage: Int?, nextPageURL: URL? = nil) {
            self.items = items
            self.nextPage = nextPage
            self.nextPageURL = nextPageURL
        }
    }

    /// 站点 `/en/search` 有 2 秒服务端冷却限制，连续翻页/补扫前自动补齐间隔。
    private var lastSearchRequestDate: Date?

    private init() {}

    // MARK: 列表 / 搜索

    func fetchCategory(
        slug: String?,
        page: Int,
        sort: VSThemesParser.Sort = .relevance,
        pageURL: URL? = nil
    ) async throws -> ListPage {
        guard let url = pageURL ?? VSThemesParser.categoryURL(slug: slug, page: page) else {
            throw ServiceError.emptyList
        }
        if page == 1 && pageURL == nil {
            // 站点排序记会话：先提交排序表单再解析重载后的列表。
            let html = try await VSThemesWebFetcher.shared.applySort(field: sort.dleField, on: url)
            return try mapList(html: html, url: url, page: page)
        }
        return try await fetchList(url: url, page: page)
    }

    func search(
        query: String,
        page: Int,
        categorySlug: String? = nil,
        pageURL: URL? = nil
    ) async throws -> ListPage {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 else {
            throw ServiceError.queryTooShort
        }
        guard let url = pageURL ?? VSThemesParser.searchURL(query: query, page: page, categorySlug: categorySlug) else {
            throw ServiceError.emptyList
        }
        if let last = lastSearchRequestDate {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < 2.2 {
                let waitNs = UInt64((2.2 - elapsed) * 1_000_000_000)
                try await Task.sleep(nanoseconds: waitNs)
            }
        }
        lastSearchRequestDate = Date()
        var html = try await VSThemesWebFetcher.shared.fetchHTML(from: url)
        if VSThemesParser.isSearchCooldownPage(html: html) {
            try await Task.sleep(nanoseconds: 2_500_000_000)
            lastSearchRequestDate = Date()
            html = try await VSThemesWebFetcher.shared.fetchHTML(from: url)
        }
        return try mapList(html: html, url: url, page: page)
    }

    /// 拉取移动端竖屏视频壁纸列表（`/en/mobile` / `/new` / `/best` / `/tag/{tag}`）。
    func fetchMobileList(
        sort: VSThemesParser.MobileSort = .all,
        page: Int,
        query: String? = nil
    ) async throws -> ListPage {
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = VSThemesParser.mobileListURL(sort: sort, tag: trimmedQuery?.isEmpty == true ? nil : trimmedQuery) else {
            throw ServiceError.emptyList
        }
        let (html, batches) = try await VSThemesWebFetcher.shared.fetchMobilePage(from: url, page: page)
        let htmlItems = try VSThemesParser.parseMobileList(html: html, baseURL: url)
        var byID: [Int: VSThemesMobileItem] = [:]
        var orderedIDs: [Int] = []

        func ingest(_ entry: VSThemesMobileItem) {
            if let existing = byID[entry.id] {
                // JSON 批次含完整 MP4/WebM 链接，优先补全 DOM 兜底条目
                if existing.videoMP4URL == nil && entry.videoMP4URL != nil {
                    byID[entry.id] = entry
                }
            } else {
                byID[entry.id] = entry
                orderedIDs.append(entry.id)
            }
        }

        for entry in htmlItems { ingest(entry) }
        for batch in batches {
            for entry in VSThemesParser.parseMobileJSONBatch(batch, baseURL: url) {
                ingest(entry)
            }
        }

        let items = orderedIDs.compactMap { byID[$0] }.map(mapMobileListItem)
        let hasMore = items.count >= max(15, page * 18)
        return ListPage(items: items, nextPage: hasMore ? page + 1 : nil, nextPageURL: nil)
    }

    private func mapMobileListItem(_ entry: VSThemesMobileItem) -> MediaItem {
        var tags = [Self.sourceName, "Mobile"]
        if entry.adult { tags.append("NSFW") }
        var options: [MediaDownloadOption] = []
        if let mp4 = entry.videoMP4URL {
            options.append(MediaDownloadOption(
                label: "MP4",
                fileSizeLabel: "",
                detailText: "9:16 · MP4",
                remoteURL: mp4
            ))
        }
        return MediaItem(
            slug: Self.mobileItemPrefix + String(entry.id),
            title: entry.title,
            pageURL: entry.detailURL,
            thumbnailURL: entry.photoURL ?? entry.detailURL,
            resolutionLabel: "9:16",
            collectionTitle: nil,
            summary: nil,
            previewVideoURL: entry.videoWebMURL ?? entry.videoMP4URL,
            previewVideoFallbackURL: entry.videoMP4URL,
            posterURL: entry.photoURL,
            tags: tags,
            exactResolution: nil,
            durationSeconds: nil,
            downloadOptions: options,
            sourceName: Self.sourceName,
            isAnimatedImage: false,
            viewCount: nil,
            authorName: nil
        )
    }

    /// 移动端详情补全：解析 `verticalFullJSON`，补齐分辨率、帧率、时长、高清封面与直链 MP4。
    func enrichMobileItem(_ item: MediaItem) async throws -> MediaItem {
        let html = try await VSThemesWebFetcher.shared.fetchHTML(from: item.pageURL)
        let detail = try VSThemesParser.parseMobileDetail(html: html, pageURL: item.pageURL)
        var tags = item.tags.filter { $0 != "NSFW" }
        if !tags.contains("Mobile") { tags.append("Mobile") }
        if detail.adult { tags.append("NSFW") }
        var options = item.downloadOptions
        if let mp4 = detail.videoMP4URL ?? item.previewVideoFallbackURL {
            let metaParts = [detail.resolution, detail.fps].compactMap { $0 }
            options = [MediaDownloadOption(
                label: detail.resolution ?? "MP4",
                fileSizeLabel: detail.sizeText ?? "",
                detailText: metaParts.isEmpty ? "9:16 · MP4" : metaParts.joined(separator: " · "),
                remoteURL: mp4
            )]
        }
        return MediaItem(
            slug: item.slug,
            title: detail.title.isEmpty ? item.title : detail.title,
            pageURL: item.pageURL,
            thumbnailURL: detail.photoURL ?? item.thumbnailURL,
            resolutionLabel: detail.resolution ?? item.resolutionLabel,
            collectionTitle: item.collectionTitle,
            summary: detail.fps ?? item.summary,
            previewVideoURL: detail.videoWebMURL ?? detail.videoMP4URL ?? item.previewVideoURL,
            previewVideoFallbackURL: detail.videoMP4URL ?? item.previewVideoFallbackURL,
            posterURL: detail.photoURL ?? item.posterURL,
            tags: tags,
            exactResolution: detail.resolution ?? item.exactResolution,
            durationSeconds: detail.durationSeconds ?? item.durationSeconds,
            downloadOptions: options,
            sourceName: Self.sourceName,
            isAnimatedImage: false,
            viewCount: detail.viewsCount ?? item.viewCount,
            authorName: detail.author ?? item.authorName,
            fileSize: parseSizeString(detail.sizeText) ?? item.fileSize
        )
    }

    private func fetchList(url: URL, page: Int) async throws -> ListPage {
        let html = try await VSThemesWebFetcher.shared.fetchHTML(from: url)
        return try mapList(html: html, url: url, page: page)
    }

    private func mapList(html: String, url: URL, page: Int) throws -> ListPage {
        let parsed = try VSThemesParser.parseList(html: html, baseURL: url)
        var items: [MediaItem] = []
        for entry in parsed.items {
            if let item = mapListItem(entry) {
                items.append(item)
            }
        }
        return ListPage(
            items: items,
            nextPage: parsed.nextPage == nil ? nil : page + 1,
            nextPageURL: parsed.nextPage
        )
    }

    /// 列表项 → MediaItem。workshop id 需详情 meta，列表阶段先以 newsID 占位 id 前缀区分来源。
    private func mapListItem(_ entry: VSThemesListItem) -> MediaItem? {
        guard let newsID = entry.newsID else { return nil }
        return MediaItem(
            slug: "vsthemes_\(newsID)",
            title: entry.title,
            pageURL: entry.detailURL,
            thumbnailURL: entry.thumbnailURL ?? entry.detailURL,
            resolutionLabel: "",
            collectionTitle: nil,
            summary: entry.author,
            previewVideoURL: entry.previewWebMURL,
            previewVideoFallbackURL: entry.previewMP4URL,
            posterURL: entry.thumbnailURL,
            tags: entry.nsfw ? [Self.sourceName, "NSFW"] : [Self.sourceName],
            exactResolution: nil,
            durationSeconds: nil,
            downloadOptions: [],
            sourceName: Self.sourceName,
            isAnimatedImage: false,
            viewCount: parseCount(entry.viewCountText),
            authorName: entry.author
        )
    }

    /// 解析详情页的本地包标识：优先真实 Steam Workshop ID；
    /// 对站内原创/自定义目录名等无 Steam ID 但具备有效下载入口的条目，兜底合成 `vsthemes_<newsID>`。
    nonisolated static func resolvedPackageID(for detail: VSThemesDetail, pageURL: URL) -> String? {
        if let workshopID = detail.workshopID, !workshopID.isEmpty {
            return workshopID
        }
        let hasDownloadablePayload = detail.downloadHash != nil
            || detail.alternateDownloadPageURL != nil
            || !detail.files.isEmpty
        if hasDownloadablePayload, let newsID = VSThemesParser.newsID(from: pageURL) {
            return "vsthemes_\(newsID)"
        }
        return nil
    }

    /// 详情补全：把列表占位项升级为 `workshop_{id}` 正式项（下载/设壁纸依赖该 id）。
    func enrichListItem(_ item: MediaItem) async throws -> MediaItem {
        guard Self.isVSThemesItem(item) else { return item }
        let detail = try await fetchDetail(url: item.pageURL)
        guard let packageID = Self.resolvedPackageID(for: detail, pageURL: item.pageURL) else {
            AppLogger.warn(.media, "VSThemes 详情页未解析到有效 Workshop/包 ID", metadata: [
                "url": item.pageURL.absoluteString,
                "title": detail.title.isEmpty ? item.title : detail.title,
                "hasHash": detail.downloadHash != nil ? "true" : "false",
                "fileCount": "\(detail.files.count)"
            ])
            throw ServiceError.missingWorkshopID
        }
        var tags = item.tags.filter { $0 != "NSFW" }
        if detail.isNSFW {
            tags.append("NSFW")
        }
        let resolvedType = detail.wallpaperType ?? (item.resolutionLabel.isEmpty ? "" : item.resolutionLabel)
        let resolvedSize = parseSizeString(detail.sizeText) ?? totalSizeBytes(detail.files) ?? item.fileSize
        return MediaItem(
            slug: Self.itemPrefix + packageID,
            title: detail.title.isEmpty ? item.title : detail.title,
            pageURL: item.pageURL,
            thumbnailURL: detail.posterURL ?? item.thumbnailURL,
            resolutionLabel: resolvedType,
            collectionTitle: detail.category ?? item.collectionTitle,
            summary: detail.description ?? item.summary,
            previewVideoURL: item.previewVideoURL,
            previewVideoFallbackURL: item.previewVideoFallbackURL,
            posterURL: detail.posterURL ?? item.posterURL,
            tags: tags,
            exactResolution: detail.resolution ?? item.exactResolution,
            durationSeconds: detail.durationSeconds ?? item.durationSeconds,
            downloadOptions: item.downloadOptions,
            sourceName: Self.sourceName,
            isAnimatedImage: false,
            viewCount: item.viewCount ?? parseCount(detail.viewCountText),
            authorName: item.authorName ?? detail.author,
            fileSize: resolvedSize
        )
    }

    /// 通过粘贴的 VSThemes 详情页链接直接解析为正式 `MediaItem`（兼容 PC 与移动端）。
    func resolveItem(from url: URL) async throws -> MediaItem {
        if VSThemesParser.isMobileDetailURL(url) {
            let html = try await VSThemesWebFetcher.shared.fetchHTML(from: url)
            let detail = try VSThemesParser.parseMobileDetail(html: html, pageURL: url)
            let seed = mapMobileListItem(VSThemesMobileItem(
                id: detail.id,
                detailURL: url,
                title: detail.title,
                photoURL: detail.photoURL,
                videoWebMURL: detail.videoWebMURL,
                videoMP4URL: detail.videoMP4URL,
                adult: detail.adult
            ))
            var tags = seed.tags
            if detail.adult, !tags.contains("NSFW") { tags.append("NSFW") }
            var options = seed.downloadOptions
            if let mp4 = detail.videoMP4URL {
                let metaParts = [detail.resolution, detail.fps].compactMap { $0 }
                options = [MediaDownloadOption(
                    label: detail.resolution ?? "MP4",
                    fileSizeLabel: detail.sizeText ?? "",
                    detailText: metaParts.isEmpty ? "9:16 · MP4" : metaParts.joined(separator: " · "),
                    remoteURL: mp4
                )]
            }
            return MediaItem(
                slug: seed.slug,
                title: detail.title,
                pageURL: url,
                thumbnailURL: detail.photoURL ?? url,
                resolutionLabel: detail.resolution ?? "9:16",
                collectionTitle: nil,
                summary: detail.fps,
                previewVideoURL: detail.videoWebMURL ?? detail.videoMP4URL,
                previewVideoFallbackURL: detail.videoMP4URL,
                posterURL: detail.photoURL,
                tags: tags,
                exactResolution: detail.resolution,
                durationSeconds: detail.durationSeconds,
                downloadOptions: options,
                sourceName: Self.sourceName,
                isAnimatedImage: false,
                viewCount: detail.viewsCount,
                authorName: detail.author,
                fileSize: parseSizeString(detail.sizeText)
            )
        }
        let detail = try await fetchDetail(url: url)
        guard let packageID = Self.resolvedPackageID(for: detail, pageURL: url) else {
            throw ServiceError.missingWorkshopID
        }
        let cleanTitle = detail.title
            .replacingOccurrences(of: "Live wallpaper «", with: "")
            .replacingOccurrences(of: "»", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = detail.isNSFW ? [Self.sourceName, "NSFW"] : [Self.sourceName]
        return MediaItem(
            slug: Self.itemPrefix + packageID,
            title: cleanTitle.isEmpty ? (VSThemesParser.newsID(from: url) ?? packageID) : cleanTitle,
            pageURL: url,
            thumbnailURL: detail.posterURL ?? url,
            resolutionLabel: detail.wallpaperType ?? "",
            collectionTitle: detail.category,
            summary: detail.description,
            previewVideoURL: nil,
            previewVideoFallbackURL: nil,
            posterURL: detail.posterURL,
            tags: tags,
            exactResolution: detail.resolution,
            durationSeconds: detail.durationSeconds,
            downloadOptions: [],
            sourceName: Self.sourceName,
            isAnimatedImage: false,
            viewCount: parseCount(detail.viewCountText),
            authorName: detail.author,
            fileSize: parseSizeString(detail.sizeText) ?? totalSizeBytes(detail.files)
        )
    }

    func fetchDetail(url: URL) async throws -> VSThemesDetail {
        let html = try await VSThemesWebFetcher.shared.fetchHTML(from: url)
        return try VSThemesParser.parseDetail(html: html, pageURL: url)
    }

    // MARK: 下载

    /// 本地优先 → 签名直链下载 → 白名单解包 → 返回 `workshop_{id}` 内容目录。
    func downloadPackage(
        item: MediaItem,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let workshopID = try await workshopID(of: item)
        if let existing = await resolveExistingLocalContentURL(itemID: item.id, workshopID: workshopID) {
            progress?(1.0)
            return existing
        }
        let root = await MainActor.run { DownloadPathManager.shared.mediaFolderURL }
        // 三阶段连续进度：取链 0→3%、下载 3→97%、解包 97→100%。
        // 取链要跑 WebView（数秒），先给一点进度，避免开头长时间停在 0。
        progress?(0.01)
        let request = try await VSThemesWebFetcher.shared.resolveDownloadURL(detailURL: item.pageURL)
        progress?(0.03)
        let zipURL = try await downloadToTemporary(request) { fraction in
            progress?(0.03 + fraction * 0.94)
        }
        defer { try? FileManager.default.removeItem(at: zipURL) }
        progress?(0.97)
        let content = try VSThemesPackageExtractor.extract(
            zipURL: zipURL, workshopID: workshopID, destinationRoot: root)
        progress?(1.0)
        return content
    }

    /// 已下载本地目录（供 VM 本地优先分支）。
    /// 仅接受已升级的 `workshop_{id}` 项（列表占位项需先 enrich）。
    func localContentURL(for item: MediaItem) async -> URL? {
        guard item.id.hasPrefix(Self.itemPrefix) else { return nil }
        let workshopID = String(item.id.dropFirst(Self.itemPrefix.count))
        return await resolveExistingLocalContentURL(itemID: item.id, workshopID: workshopID)
    }

    /// 本地优先定位已有包：先查 MediaLibraryService 记录，再通过 WorkshopPathIdentity 扫描重命名目录，最后回退 `workshop_{id}`。
    private func resolveExistingLocalContentURL(itemID: String, workshopID: String) async -> URL? {
        let fm = FileManager.default
        let (recordedPath, mediaFolder) = await MainActor.run { () -> (String?, URL) in
            let record = MediaLibraryService.shared.downloadRecord(for: itemID)
                ?? MediaLibraryService.shared.downloadRecord(for: Self.itemPrefix + workshopID)
            let path = (record?.isActive == true && record?.localFilePath.isEmpty == false)
                ? record?.localFilePath
                : nil
            return (path, DownloadPathManager.shared.mediaFolderURL)
        }

        if let recordedPath, fm.fileExists(atPath: recordedPath) {
            let recordedURL = URL(fileURLWithPath: recordedPath)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: recordedURL.path, isDirectory: &isDir), isDir.boolValue {
                let resolved = WorkshopService.canonicalWorkshopContentURL(
                    for: workshopID,
                    startingAt: recordedURL
                )
                if fm.fileExists(atPath: resolved.appendingPathComponent("project.json").path) {
                    return resolved
                }
            }
        }

        if let folder = WorkshopPathIdentity.findWorkshopFolder(
            in: mediaFolder,
            matchingWorkshopID: workshopID
        ) {
            let resolved = WorkshopService.canonicalWorkshopContentURL(
                for: workshopID,
                startingAt: folder
            )
            if fm.fileExists(atPath: resolved.appendingPathComponent("project.json").path) {
                return resolved
            }
        }

        let target = mediaFolder.appendingPathComponent(Self.itemPrefix + workshopID, isDirectory: true)
        if fm.fileExists(atPath: target.appendingPathComponent("project.json").path) {
            return target
        }
        return nil
    }

    static func isVSThemesItem(_ item: MediaItem) -> Bool {
        item.sourceName == sourceName || item.slug.hasPrefix("vsthemes_")
    }

    /// 移动端竖屏视频壁纸项（走原生 MP4 下载与播放，不走 Steam Workshop zip 管线）。
    static func isVSThemesMobileItem(_ item: MediaItem) -> Bool {
        item.slug.hasPrefix(mobileItemPrefix) || item.pageURL.path.contains("/mobile/")
    }

    /// PC 端 Wallpaper Engine 镜像项（走 Workshop zip 管线）。
    static func isVSThemesWorkshopItem(_ item: MediaItem) -> Bool {
        isVSThemesItem(item) && !isVSThemesMobileItem(item)
    }

    /// NSFW 标记项（列表封面 nsfw 段 / 详情 enrich 打标）。
    static func isNSFW(_ item: MediaItem) -> Bool {
        item.tags.contains("NSFW")
    }

    /// 分级过滤（纯函数，可离线单测）。三档语义对齐壁纸引擎：
    /// - SFW（`.everyone`）：仅显示非 NSFW 条目；
    /// - Sketchy（`.questionable`）：显示全部（站点无独立 Sketchy 级，含边界内容）；
    /// - NSFW（`.mature`）：严格仅显示 NSFW 条目，绝不混入 SFW 充数。
    nonisolated static func filter(
        _ items: [MediaItem],
        level: WorkshopSourceManager.WorkshopContentLevel
    ) -> [MediaItem] {
        switch level {
        case .everyone:
            return items.filter { !isNSFW($0) }
        case .questionable:
            return items
        case .mature:
            return items.filter { isNSFW($0) }
        }
    }

    /// 用户是否已选择 NSFW 分级（由 VM 同步）；未选择时 NSFW 项禁止下载。
    nonisolated(unsafe) private static var nsfwSelectionEnabled = false
    nonisolated static func setNSFWSelectionEnabled(_ enabled: Bool) { nsfwSelectionEnabled = enabled }
    nonisolated static var showNSFWEnabled: Bool { nsfwSelectionEnabled }

    func workshopID(of item: MediaItem) async throws -> String {
        if item.id.hasPrefix(Self.itemPrefix) {
            return String(item.id.dropFirst(Self.itemPrefix.count))
        }
        // 列表占位项：详情 meta/安装说明取 id，无 Steam ID 的站内原创包兜底合成 `vsthemes_<newsID>`。
        let detail = try await fetchDetail(url: item.pageURL)
        guard let id = Self.resolvedPackageID(for: detail, pageURL: item.pageURL) else {
            throw ServiceError.missingWorkshopID
        }
        return id
    }

    // MARK: 工具

    /// 签名直链下载：复用全局 `ProgressDownload`（delegate 驱动，真实字节进度）。
    private func downloadToTemporary(
        _ request: URLRequest,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 1800
        configuration.httpCookieStorage = HTTPCookieStorage.shared
        configuration.waitsForConnectivity = false
        let result = try await ProgressDownload.download(
            request: request,
            configuration: configuration,
            progress: progress
        )
        guard (200...299).contains(result.statusCode) else {
            try? FileManager.default.removeItem(at: result.fileURL)
            throw URLError(.badServerResponse)
        }
        return result.fileURL
    }

    private func parseCount(_ text: String?) -> Int? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let lowered = text.lowercased()
        let numeric = lowered.replacingOccurrences(of: #"[^0-9\.]"#, with: "", options: .regularExpression)
        guard let value = Double(numeric) else { return nil }
        if lowered.contains("k") { return Int(value * 1_000) }
        if lowered.contains("m") { return Int(value * 1_000_000) }
        return Int(value)
    }

    private func parseSizeString(_ text: String?) -> Int64? {
        guard let text else { return nil }
        let s = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let num = s.replacingOccurrences(of: #"[^0-9\.]"#, with: "", options: .regularExpression)
        guard let value = Double(num) else { return nil }
        if s.contains("gb") { return Int64(value * 1_073_741_824) }
        if s.contains("mb") { return Int64(value * 1_048_576) }
        if s.contains("kb") { return Int64(value * 1_024) }
        return Int64(value)
    }

    private func totalSizeBytes(_ files: [VSThemesFileEntry]) -> Int64? {
        var total: Double = 0
        var found = false
        for file in files {
            let label = file.sizeText.lowercased().replacingOccurrences(of: " ", with: "")
            let numeric = label.replacingOccurrences(of: #"[^0-9\.]"#, with: "", options: .regularExpression)
            guard let value = Double(numeric) else { continue }
            found = true
            if label.contains("gb") { total += value * 1_073_741_824 }
            else if label.contains("kb") { total += value * 1_024 }
            else if label.contains("mb") { total += value * 1_048_576 }
            else { total += value }
        }
        return found ? Int64(total) : nil
    }
}