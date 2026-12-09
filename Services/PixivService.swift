import Foundation
import ImageIO

// MARK: - Pixiv 壁纸数据源服务
///
/// Pixiv (https://www.pixiv.net/) 是日本最大的插画社区，以 ACG 插画为主。
/// 本 Service 负责：
///   1. 调用 Pixiv Web AJAX API 获取数据（排行榜 / 搜索 / 详情）
///   2. 将 Pixiv 数据映射为标准 Wallpaper 模型
///   3. 图片下载（i.pximg.net 必须携带 Referer）
///
/// API 参考：
///   - 排行榜：/ranking.php?format=json
///   - 搜索：/ajax/search/artworks/{word}
///   - 详情：/ajax/illust/{id}
actor PixivService {
    static let shared = PixivService()

    private let networkService = NetworkService.shared

    /// 基础 URL
    private let baseURL = "https://www.pixiv.net"

    /// 开源 Pixiv 客户端（pixiv-viewer / HibiAPI）常用的 Pixiv App API 公共代理实例（按顺序自动故障切换）。
    /// 用于未登录时的 R-18 榜单/搜索，以及 Pixiv Web 匿名访问 R-18 分镜（/pages 404）/动图元数据时的兜底。
    private let hibiAPIBases: [String] = [
        "https://hibiapi.getloli.com/api/pixiv",
        "https://api.cocomi.eu.org/api/pixiv"
    ]
    private var preferredHibiAPIIndex: Int = 0

    /// 请求限速：两次请求之间至少间隔的时间（对齐 KonachanService 模式）
    private let minimumRequestInterval: TimeInterval = 0.5
    private var lastRequestTime: Date = .distantPast

    /// Ugoira 详情页预览帧序列内存缓存（LRU 上限 3 条，避免反复下载同一动图 ZIP）
    private var ugoiraPreviewCache: [String: PixivUgoiraPreviewSequence] = [:]
    private var ugoiraPreviewCacheOrder: [String] = []
    private let maxUgoiraPreviewCacheCount = 3

    // MARK: - 公开 API

    /// 排行榜
    /// - Parameters:
    ///   - mode: 排行模式（daily/weekly/monthly/rookie/male/female/daily_r18/...）
    ///   - page: 页码，从 1 开始
    ///   - date: 可选，历史排行日期（格式 YYYYMMDD）
    ///   - content: 可选，内容类型（illust/manga/ugoira）。传 nil 时走 API 默认（illust+manga 混合）
    /// - Returns: 标准 WallpaperSearchResponse
    func ranking(
        mode: String = "daily",
        page: Int = 1,
        date: String? = nil,
        content: String? = "illust",
        preferAppProxy: Bool = false,
        hideAI: Bool = false
    ) async throws -> WallpaperSearchResponse {
        if preferAppProxy {
            return try await hibiRanking(
                webMode: mode,
                page: page,
                date: date,
                content: content,
                hideAI: hideAI
            )
        }

        guard var components = URLComponents(string: baseURL) else {
            throw NetworkError.invalidResponse
        }
        components.path = "/ranking.php"
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "mode", value: mode),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "p", value: "\(page)")
        ]
        if let content = content {
            queryItems.append(URLQueryItem(name: "content", value: content))
        }
        if let date = date {
            queryItems.append(URLQueryItem(name: "date", value: date))
        }
        components.queryItems = queryItems

        guard let url = components.url else {
            throw NetworkError.invalidResponse
        }

        print("📊 [PixivService] ========== Ranking Request ==========")
        print("📊 [PixivService] URL: \(url.absoluteString)")
        print("📊 [PixivService] Mode: \(mode), Page: \(page), Content: \(String(describing: content))")
        await enforceRateLimit()

        let response: PixivRankingResponse
        do {
            response = try await networkService.fetch(
                PixivRankingResponse.self,
                from: url,
                headers: defaultHeaders
            )
            print("✅ [PixivService] Success: \(response.contents.count) items, rankTotal=\(response.rankTotal)")
        } catch {
            // R18 排行榜直连 403/404（未登录或账号未开启 R-18 显示）时，自动回退到 HibiAPI App API 代理
            if mode.lowercased().contains("r18") {
                print("⚠️ [PixivService] R18 排行榜直连失败（\(error.localizedDescription)），回退到 HibiAPI 代理")
                return try await hibiRanking(
                    webMode: mode,
                    page: page,
                    date: date,
                    content: content,
                    hideAI: hideAI
                )
            }
            print("❌ [PixivService] Error fetching ranking: \(error)")
            throw error
        }

        let wallpapers = response.contents.map { $0.toWallpaper() }
        let hasMore = response.next != nil
        let total = response.rankTotal
        let lastPage = hasMore ? (response.contents.isEmpty ? page : (total / response.contents.count + 1)) : page

        let meta = WallpaperSearchResponse.Meta(
            query: nil,
            currentPage: page,
            perPage: .int(response.contents.count),
            total: total,
            lastPage: lastPage,
            seed: nil
        )

        return WallpaperSearchResponse(meta: meta, data: wallpapers)
    }

    /// 搜索
    /// - Parameters:
    ///   - word: 搜索词
    ///   - page: 页码，从 1 开始
    ///   - sort: 排序（date_d/date/popular_d/popular_male_d/popular_female_d）
    ///   - mode: 内容分级（all/safe/r18）
    ///   - workType: 作品类型（映射到 URL path 而非 query 参数）
    ///     - `.all` / `.illust` / `.illust_and_ugoira` → /ajax/search/artworks/{word}（插画+漫画混合）
    ///     - `.manga` → /ajax/search/manga/{word}（仅漫画）
    ///     - `.ugoira` → /ajax/search/artworks/{word} + 客户端按 illustType==2 过滤（无独立 endpoint，分页不精确）
    ///   - aiType: Pixiv Web 搜索 ai_type 参数。0=全部（默认）；1=屏蔽 AI（仅传此值有效）
    /// - Note: Pixiv Web 搜索 API 不支持 query 形式的 `type` 参数过滤；必须通过 URL path 前缀区分类型。
    /// - Returns: 标准 WallpaperSearchResponse
    func search(
        word: String,
        page: Int = 1,
        sort: String = "date_d",
        mode: String = "all",
        workType: PixivWorkType = .all,
        aiType: Int? = nil,
        preferAppProxy: Bool = false
    ) async throws -> (WallpaperSearchResponse, relatedTags: [String]) {
        if preferAppProxy {
            return try await hibiSearch(
                word: word,
                page: page,
                sort: sort,
                mode: mode,
                workType: workType,
                aiType: aiType
            )
        }

        // Pixiv Web 搜索 API 没有 ugoira 端点（/ajax/search/ugoira/{word} 404），
        // 且 /ajax/search/artworks/{word} 返回数据中不含 illustType==2 的 ugoira 作品。
        // 因此在搜索模式下遇到 ugoira 直接返回空结果，引导用户改用排行榜的 ugoira 分类。
        if workType == .ugoira {
            print("⚠️ [PixivService] 搜索模式下选择 ugoira：Pixiv Web 搜索 API 不支持 ugoira 类型，返回空结果。请改用排行榜模式。")
            let empty = WallpaperSearchResponse(
                meta: WallpaperSearchResponse.Meta(
                    query: word, currentPage: page, perPage: .int(0), total: 0, lastPage: 1, seed: nil),
                data: []
            )
            return (empty, relatedTags: [])
        }

        guard var components = URLComponents(string: baseURL) else {
            throw NetworkError.invalidResponse
        }
        // URLComponents 会自动对 path 进行编码，不需要手动编码
        // Pixiv Web 搜索按 path 前缀区分类型：
        //   - /ajax/search/artworks/{word} → 全部（插画+漫画混合；不含 ugoira）
        //   - /ajax/search/manga/{word}    → 仅漫画
        //   - /ajax/search/ugoira/{word}   → 不存在（404）
        let searchPath: String
        switch workType {
        case .manga:
            searchPath = "/ajax/search/manga/\(word)"
        case .ugoira:
            // 上面的 early-return 已经拦截，此分支保留为防御性代码
            searchPath = "/ajax/search/artworks/\(word)"
        case .all, .illust:
            searchPath = "/ajax/search/artworks/\(word)"
        }
        components.path = searchPath
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "word", value: word),
            URLQueryItem(name: "order", value: sort),
            URLQueryItem(name: "mode", value: mode),
            URLQueryItem(name: "p", value: "\(page)"),
            URLQueryItem(name: "s_mode", value: "s_tag")
        ]
        // Pixiv Web：ai_type=1 表示屏蔽 AI 作品；其余值（包括 0/2）均视为不过滤
        if let aiType = aiType, aiType == 1 {
            queryItems.append(URLQueryItem(name: "ai_type", value: "1"))
        }
        components.queryItems = queryItems

        guard let url = components.url else {
            throw NetworkError.invalidResponse
        }

        print("🔍 [PixivService] ========== Search Request ==========")
        print("🔍 [PixivService] URL: \(url.absoluteString)")
        print("🔍 [PixivService] Params: word=\(word), workType=\(workType.rawValue), mode=\(mode), sort=\(sort), page=\(page)")
        print("🔍 [PixivService] Headers: \(defaultHeaders)")
        await enforceRateLimit()

        // 使用 networkService 发起请求（携带 defaultHeaders），与 ranking/illustDetail 等方法保持一致
        do {
            let data = try await networkService.fetchData(from: url, headers: defaultHeaders)

            // 尝试打印部分 JSON 响应（前 500 字符）
            if let jsonString = String(data: data, encoding: .utf8) {
                let preview = String(jsonString.prefix(500))
                print("🔍 [PixivService] Response preview: \(preview)...")
            }

            // 尝试解码
            let decoded = try JSONDecoder().decode(PixivSearchResponse.self, from: data)
            
            if decoded.error {
                print("❌ [PixivService] API returned error: \(decoded.body)")
                throw NetworkError.invalidResponse
            }

            print("✅ [PixivService] Search success: \(decoded.body.illustManga.data.count) items, total=\(decoded.body.illustManga.total)")
            let rawItems = decoded.body.illustManga.data
            // 客户端类型过滤：Pixiv Web 搜索 API 不按 query 参数 `type` 返回过滤结果，需在客户端按 illustType 再筛一次
            //   illustType: 0 = illust, 1 = manga, 2 = ugoira
            //   注意：.ugoira 已在方法入口 early-return，这里仅处理 illust / manga / all
            let filteredItems: [PixivSearchItem]
            switch workType {
            case .illust:
                filteredItems = rawItems.filter { $0.illustType == 0 }
            case .manga:
                // 已通过 URL path 在服务端过滤，这里兜底
                filteredItems = rawItems.filter { $0.illustType == 1 }
            case .all, .ugoira:
                filteredItems = rawItems
            }
            let wallpapers = filteredItems.map { $0.toWallpaper() }
            let block = decoded.body.illustManga
            let relatedTags = decoded.body.relatedTags ?? []

            let meta = WallpaperSearchResponse.Meta(
                query: word,
                currentPage: page,
                perPage: .int(filteredItems.count),
                total: block.total,
                lastPage: block.lastPage,
                seed: nil
            )

            return (WallpaperSearchResponse(meta: meta, data: wallpapers), relatedTags: relatedTags)
        } catch {
            print("❌ [PixivService] Search failed with error: \(error)")
            print("❌ [PixivService] Error description: \(String(describing: error))")
            if let decodingError = error as? DecodingError {
                print("❌ [PixivService] Decoding error details: \(decodingError.localizedDescription)")
                switch decodingError {
                case .keyNotFound(let key, let context):
                    print("❌ [PixivService] Missing key: \(key.stringValue) in \(context.debugDescription)")
                case .typeMismatch(let type, let context):
                    print("❌ [PixivService] Type mismatch: expected \(type) in \(context.debugDescription)")
                case .valueNotFound(let type, let context):
                    print("❌ [PixivService] Value missing: expected \(type) in \(context.debugDescription)")
                case .dataCorrupted(let context):
                    print("❌ [PixivService] Data corrupted: \(context.debugDescription)")
                @unknown default:
                    print("❌ [PixivService] Unknown decoding error")
                }
            }
            throw error
        }
    }

    /// 作品详情
    /// - Parameter id: 作品 ID
    /// - Returns: 详情 body
    func illustDetail(id: String) async throws -> PixivIllustDetailBody {
        guard let url = URL(string: "\(baseURL)/ajax/illust/\(id)") else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()

        do {
            let response = try await networkService.fetch(
                PixivIllustDetailResponse.self,
                from: url,
                headers: defaultHeaders
            )

            guard !response.error else {
                throw NetworkError.invalidResponse
            }

            return response.body
        } catch {
            if let fallback = try? await hibiIllust(id: id) {
                return fallback.toIllustDetailBody()
            }
            throw error
        }
    }

    /// 漫画分镜页列表（多页漫画专用）
    /// - Parameter id: 作品 ID
    /// - Returns: 每页 URL 集合
    func mangaPages(id: String) async throws -> [PixivMangaPageEntry] {
        guard let url = URL(string: "\(baseURL)/ajax/illust/\(id)/pages") else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()

        do {
            let response = try await networkService.fetch(
                PixivMangaPagesResponse.self,
                from: url,
                headers: defaultHeaders
            )

            guard !response.error, !response.body.isEmpty else {
                throw NetworkError.invalidResponse
            }

            return response.body
        } catch {
            // 未登录访问 R-18 作品的 /ajax/illust/{id}/pages 会返回 404，回退 HibiAPI 的 meta_pages
            if let fallback = try? await hibiIllust(id: id) {
                let pages = fallback.toMangaPages()
                if !pages.isEmpty {
                    return pages
                }
            }
            throw error
        }
    }

    /// 漫画系列章节列表
    /// - Parameter seriesId: 系列 ID
    /// - Returns: 系列元信息 + 章节列表
    func seriesChapters(seriesId: String) async throws -> PixivSeriesBody {
        guard let url = URL(string: "\(baseURL)/ajax/series/\(seriesId)") else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()

        let response = try await networkService.fetch(
            PixivSeriesResponse.self,
            from: url,
            headers: defaultHeaders
        )

        guard !response.error else {
            throw NetworkError.invalidResponse
        }

        return response.body
    }

    /// 关联作品
    /// - Parameters:
    ///   - id: 作品 ID
    ///   - limit: 返回数量
    /// - Returns: 关联作品列表
    func relatedIllusts(id: String, limit: Int = 18) async throws -> [PixivSearchItem] {
        guard let url = URL(string: "\(baseURL)/ajax/illust/\(id)/recommend/init?limit=\(limit)") else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()

        let response = try await networkService.fetch(
            PixivRelatedResponse.self,
            from: url,
            headers: defaultHeaders
        )

        guard !response.error else {
            throw NetworkError.invalidResponse
        }

        return response.body.illusts
    }

    /// 用户全部作品
    /// - Parameter userId: 用户 ID
    /// - Returns: 用户作品列表
    func userAllIllusts(userId: String) async throws -> PixivUserProfileBody {
        guard let url = URL(string: "\(baseURL)/ajax/user/\(userId)/profile/all") else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()

        let response = try await networkService.fetch(
            PixivUserProfileResponse.self,
            from: url,
            headers: defaultHeaders
        )

        guard !response.error else {
            throw NetworkError.invalidResponse
        }

        return response.body
    }

    /// 批量获取用户作品元数据。`profile/all` 只返回作品 ID；本接口补齐封面、标题与作者信息。
    func userIllusts(
        userId: String,
        illustIDs: [String],
        workCategory: String = "illustManga"
    ) async throws -> [PixivSearchItem] {
        let requestedIDs = Array(illustIDs.prefix(24))
        guard !requestedIDs.isEmpty,
              var components = URLComponents(string: baseURL) else {
            return []
        }

        components.path = "/ajax/user/\(userId)/profile/illusts"
        // Pixiv 将缺少这两个参数的请求判为 400（"不正なリクエスト"）。
        components.queryItems = [
            URLQueryItem(name: "work_category", value: workCategory),
            URLQueryItem(name: "is_first_page", value: "1")
        ] + requestedIDs.map { URLQueryItem(name: "ids[]", value: $0) }

        guard let url = components.url else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()

        let response = try await networkService.fetch(
            PixivUserIllustsResponse.self,
            from: url,
            headers: defaultHeaders
        )

        guard !response.error else {
            throw NetworkError.invalidResponse
        }

        return Array(response.body.works.values)
    }

    /// 下载图片（i.pximg.net 必须携带 Referer）
    /// - Parameter url: 图片 URL
    /// - Returns: 图片数据
    func downloadImage(url: String) async throws -> Data {
        guard let imageURL = URL(string: url) else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()

        return try await networkService.fetchData(
            from: imageURL,
            headers: [
                "Referer": "https://www.pixiv.net/",
                "User-Agent": defaultHeaders["User-Agent"] ?? "Mozilla/5.0"
            ]
        )
    }

    /// 解析 Pixiv 作品的权威原图 / 高清预览 URL。
    /// 优先级：
    /// 1. 已知 URL 中已确认的 `i.pximg.net/img-original/...`（零额外请求）
    /// 2. `/ajax/illust/{id}/pages` 首帧（轻量，且匿名访问 `sl >= 4` 作品时仍返回真实 `urls.original`）
    /// 3. `/ajax/illust/{id}` 的 `urls.original` / `urls.regular`（兜底）
    func resolveImageURLs(
        id: String,
        knownURLs: [String] = []
    ) async -> (original: String?, regular: String?) {
        let confirmedOriginal = knownURLs.first(where: Self.isConfirmedOriginalURL)
        let confirmedRegular = knownURLs.first(where: {
            $0.hasPrefix("https://") && !Self.isLowResThumbnailURL($0) && !Self.isConfirmedOriginalURL($0)
        })
        if let confirmedOriginal {
            return (confirmedOriginal, confirmedRegular ?? confirmedOriginal)
        }

        var regularCandidate = confirmedRegular
        if let pages = try? await mangaPages(id: id), let first = pages.first {
            let pageOriginal = Self.validHTTPSURL(first.urls.original)
            let pageRegular = Self.validHTTPSURL(first.urls.regular)
            if let pageOriginal {
                return (pageOriginal, pageRegular ?? regularCandidate ?? pageOriginal)
            }
            if let pageRegular {
                regularCandidate = pageRegular
            }
        }

        if let detail = try? await illustDetail(id: id) {
            let detailOriginal = Self.validHTTPSURL(detail.urls.original)
            let detailRegular = Self.validHTTPSURL(detail.urls.regular)
            if let detailOriginal {
                return (detailOriginal, detailRegular ?? regularCandidate ?? detailOriginal)
            }
            if let detailRegular {
                regularCandidate = detailRegular
            }
        }

        return (nil, regularCandidate)
    }

    /// 下载 Pixiv 作品原图，绝不把缩略图静默伪装成原图落盘。
    /// - 解析与下载两步严格分离：一旦确认原图 URL，原图下载失败会直接向上抛错供队列重试或提示，
    ///   不会退回下载 `c/240x480` / `c/480x960` / `c/250x250` 缩略图。
    /// - 当 `/pages` 与 `illustDetail` 均未给出原图 URL（如 API 临时不可达）时，
    ///   尝试从已知缩略图推导 `img-original` 候选（`.jpg` / `.png`）并验证下载。
    func downloadOriginalImage(
        id: String,
        knownURLs: [String] = [],
        fallbackThumbURL: String? = nil
    ) async throws -> (data: Data, resolvedURL: String) {
        let resolved = await resolveImageURLs(id: id, knownURLs: knownURLs)
        if let originalURL = resolved.original {
            let data = try await downloadImage(url: originalURL)
            return (data, originalURL)
        }

        var candidateSeeds = knownURLs
        if let regular = resolved.regular {
            candidateSeeds.insert(regular, at: 0)
        }
        if let fallbackThumbURL, !fallbackThumbURL.isEmpty {
            candidateSeeds.append(fallbackThumbURL)
        }

        var candidates: [String] = []
        var seen: Set<String> = []
        for seed in candidateSeeds {
            for candidate in Self.originalImageCandidates(from: seed) where seen.insert(candidate).inserted {
                candidates.append(candidate)
            }
        }

        var lastError: Error?
        for candidate in candidates {
            do {
                let data = try await downloadImage(url: candidate)
                return (data, candidate)
            } catch NetworkError.httpError(404) {
                lastError = NetworkError.httpError(404)
                continue
            } catch {
                throw error
            }
        }

        // 仅当接口明确给出了非缩略图的 master1200 regular，且所有原图推导均 404 时才退回 regular，
        // 绝不静默退回 c/240x480、c/480x960、c/250x250 等低清缩略图。
        if let regular = resolved.regular, !Self.isLowResThumbnailURL(regular) {
            AppLogger.warn(.wallpaper, "Pixiv 原图链接不可用，降级为 master1200 预览图", metadata: [
                "id": id,
                "url": regular
            ])
            let data = try await downloadImage(url: regular)
            return (data, regular)
        }

        throw lastError ?? NetworkError.invalidResponse
    }

    // MARK: - 便捷方法

    /// 获取日榜（首页）
    func fetchDaily(limit: Int = 24) async throws -> [Wallpaper] {
        let response = try await ranking(mode: "daily", page: 1)
        return Array(response.data.prefix(limit))
    }

    /// 获取周榜
    func fetchWeekly(limit: Int = 24) async throws -> [Wallpaper] {
        let response = try await ranking(mode: "weekly", page: 1)
        return Array(response.data.prefix(limit))
    }

    /// 获取月榜
    func fetchMonthly(limit: Int = 24) async throws -> [Wallpaper] {
        let response = try await ranking(mode: "monthly", page: 1)
        return Array(response.data.prefix(limit))
    }

    /// 获取热门（日榜，用于首页精选）
    func fetchFeatured(limit: Int = 24) async throws -> [Wallpaper] {
        return try await fetchDaily(limit: limit)
    }

    /// 获取最新（日榜，用于首页最新）
    func fetchLatest(limit: Int = 8) async throws -> [Wallpaper] {
        return try await fetchDaily(limit: limit)
    }

    /// 获取 Top（周榜，用于首页 Top）
    func fetchTop(limit: Int = 8) async throws -> [Wallpaper] {
        return try await fetchWeekly(limit: limit)
    }

    /// 首页 hero 原图解析（单条）：优先解析真实 `img-original` 原图 URL，失败时退回 `regular`（master1200）。
    /// 供 ViewModel 按轮播展示顺序逐张落地，避免第 1 张要等完 8 张接口才变清晰。
    func resolveHomeHeroURLs(for item: Wallpaper) async -> (original: String?, regular: String?) {
        guard item.source == "pixiv" || item.id.hasPrefix("pixiv_") else {
            return (nil, nil)
        }
        let illustID = item.id.hasPrefix("pixiv_")
            ? String(item.id.dropFirst("pixiv_".count))
            : item.id
        guard !illustID.isEmpty else {
            return (nil, nil)
        }
        let known = [item.thumbs.original, item.path, item.thumbs.large].filter { !$0.isEmpty }
        let resolved = await resolveImageURLs(id: illustID, knownURLs: known)
        let regularFallback = resolved.regular ?? Self.masterPreviewURL(from: item.path)
        return (resolved.original, regularFallback)
    }

    /// 首页 hero 高清解析：排行接口只给 c/480x960 小图，hero 整幅拉伸会糊。
    /// 对候选解析真实原图 URL（优先 `/ajax/illust/{id}/pages` 首帧 `original`，回退 `regular` / master1200 推导）。
    func homeHighResURLs(for items: [Wallpaper]) async -> [String: String] {
        var result: [String: String] = [:]
        for item in items {
            if Task.isCancelled { break }
            let resolved = await resolveHomeHeroURLs(for: item)
            if let best = resolved.original ?? resolved.regular {
                result[item.id] = best
            }
        }
        return result
    }

    /// 判断是否为 Pixiv 确认的原图直链（`i.pximg.net/img-original/...`，无 `/c/` 缩放裁切）。
    static func isConfirmedOriginalURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "i.pximg.net" else { return false }
        return url.path.hasPrefix("/img-original/")
    }

    /// 判断是否为带 `/c/<size>/` 尺寸裁切前缀的 Pixiv 缩略图 URL。
    static func isLowResThumbnailURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              url.host?.lowercased() == "i.pximg.net" else { return false }
        return url.path.hasPrefix("/c/")
    }

    /// 从 Pixiv 缩略图或 master1200 URL 推导可能的 `img-original` 原图候选（`.jpg` / `.png`）。
    /// 仅作为 `/pages` 与 `illustDetail` 均不可用时的原图兜底，不返回任何 `/c/` 缩略图。
    static func originalImageCandidates(from urlString: String) -> [String] {
        if isConfirmedOriginalURL(urlString) {
            return [urlString]
        }
        guard let url = URL(string: urlString),
              url.host?.lowercased() == "i.pximg.net" else { return [] }
        var path = url.path
        if path.hasPrefix("/c/") {
            let rest = path.dropFirst(3)
            guard let slash = rest.firstIndex(of: "/") else { return [] }
            path = String(rest[slash...])
        }
        path = path.replacingOccurrences(of: "/custom-thumb/", with: "/img-master/")
        guard path.hasPrefix("/img-master/") else { return [] }

        let origPath = "/img-original/" + path.dropFirst("/img-master/".count)
        let nsPath = origPath as NSString
        let dir = nsPath.deletingLastPathComponent
        let baseName = (nsPath.lastPathComponent as NSString).deletingPathExtension
        let stem = baseName
            .replacingOccurrences(of: "_custom1200", with: "")
            .replacingOccurrences(of: "_square1200", with: "")
            .replacingOccurrences(of: "_master1200", with: "")
        guard !stem.isEmpty else { return [] }

        // 标准插画/漫画页：`<illustID>_p<N>`；动图首帧缩略图无 `_p<N>`，原图为 `<illustID>_ugoira0`
        if stem.range(of: #"_p\d+$"#, options: .regularExpression) != nil {
            return [
                "https://i.pximg.net\(dir)/\(stem).jpg",
                "https://i.pximg.net\(dir)/\(stem).png"
            ]
        }
        if stem.allSatisfy(\.isNumber) {
            return [
                "https://i.pximg.net\(dir)/\(stem)_ugoira0.jpg",
                "https://i.pximg.net\(dir)/\(stem)_ugoira0.png"
            ]
        }
        return []
    }

    /// 从 Pixiv 缩略图 URL 推导 master1200 预览 URL。
    /// 排行：i.pximg.net/c/240x480/img-master/img/…/123_p0_master1200.jpg
    /// 搜索：i.pximg.net/c/240x480/custom-thumb/img/…/123_p0_custom1200.jpg（或 _square1200）
    /// 目标：i.pximg.net/img-master/img/…/123_p0_master1200.jpg
    /// 非 pximg 域 / 非 master 缩略图路径返回 nil。
    static func masterPreviewURL(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              url.host?.lowercased() == "i.pximg.net" else { return nil }
        var path = url.path
        // 去掉 c/<size>/ 尺寸前缀
        if path.hasPrefix("/c/") {
            let rest = path.dropFirst(3)
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            path = String(rest[slash...])
        }
        // custom-thumb 与 img-master 目录结构一致，统一到 img-master
        path = path.replacingOccurrences(of: "/custom-thumb/", with: "/img-master/")
        guard path.hasPrefix("/img-master/") else { return nil }
        let nsPath = path as NSString
        let dir = nsPath.deletingLastPathComponent
        let ext = nsPath.pathExtension
        let baseName = (nsPath.lastPathComponent as NSString).deletingPathExtension
        let stem = baseName
            .replacingOccurrences(of: "_custom1200", with: "")
            .replacingOccurrences(of: "_square1200", with: "")
            .replacingOccurrences(of: "_master1200", with: "")
        let file = ext.isEmpty ? stem + "_master1200" : "\(stem)_master1200.\(ext)"
        return "https://i.pximg.net\(dir)/\(file)"
    }

    private static func validHTTPSURL(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.hasPrefix("https://") else { return nil }
        return trimmed
    }

    /// 获取热门标签（从日榜前 50 名中提取高频标签）
    /// - Parameter limit: 返回数量，默认 6
    func fetchHotTags(limit: Int = 6) async throws -> [PixivHotTag] {
        // 从日榜前 50 名中提取标签
        let response = try await ranking(mode: "daily", page: 1, content: "illust")
        
        // 取前 50 名的标签
        let topItems = Array(response.data.prefix(50))
        
        // 统计标签出现频率
        var tagCounts: [String: Int] = [:]
        for wallpaper in topItems {
            if let tags = wallpaper.tags {
                for tag in tags {
                    tagCounts[tag.name, default: 0] += 1
                }
            }
        }
        
        // 按频率排序，取前 limit 个
        let sortedTags = tagCounts
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { PixivHotTag(name: $0.key, count: $0.value) }
        
        return Array(sortedTags)
    }

    // MARK: - Pixiv Ugoira（动图）

    /// 获取 Ugoira 元数据（ZIP 帧包地址与每帧延迟时间表）
    func ugoiraMeta(id: String) async throws -> PixivUgoiraMetaBody {
        guard let url = URL(string: "\(baseURL)/ajax/illust/\(id)/ugoira_meta") else {
            throw NetworkError.invalidResponse
        }

        await enforceRateLimit()
        do {
            let response = try await networkService.fetch(
                PixivUgoiraMetaResponse.self,
                from: url,
                headers: defaultHeaders
            )
            guard !response.error, !response.body.frames.isEmpty else {
                throw PixivUgoiraError.invalidMeta
            }
            return response.body
        } catch {
            if let fallback = try? await hibiUgoiraMeta(id: id) {
                return fallback
            }
            throw error
        }
    }

    /// 加载详情页 Ugoira 预览帧序列（优先 600px `src` ZIP，带 3 条 LRU 内存缓存）
    func loadUgoiraPreview(id: String, maxPixelEdge: Int = 1200) async throws -> PixivUgoiraPreviewSequence {
        if let cached = ugoiraPreviewCache[id] {
            if let idx = ugoiraPreviewCacheOrder.firstIndex(of: id) {
                ugoiraPreviewCacheOrder.remove(at: idx)
            }
            ugoiraPreviewCacheOrder.append(id)
            return cached
        }

        let meta = try await ugoiraMeta(id: id)
        try Task.checkCancellation()

        let zipURL = Self.validHTTPSURL(meta.src) ?? Self.validHTTPSURL(meta.originalSrc)
        guard let zipURL else {
            throw PixivUgoiraError.invalidMeta
        }

        let zipData = try await downloadImage(url: zipURL)
        try Task.checkCancellation()

        let sequence = try await Task.detached(priority: .userInitiated) {
            try PixivUgoiraPacker.buildPreviewSequence(
                illustID: id,
                zipData: zipData,
                frames: meta.frames,
                maxPixelEdge: maxPixelEdge
            )
        }.value

        try Task.checkCancellation()
        storeUgoiraPreviewInCache(sequence)
        return sequence
    }

    /// 清空 Ugoira 预览帧内存缓存（内存压力时调用）
    func clearUgoiraPreviewCache() {
        ugoiraPreviewCache.removeAll()
        ugoiraPreviewCacheOrder.removeAll()
    }

    /// 下载原画 Ugoira ZIP 并用内置 ffmpeg 按每帧 delay 合成高画质循环 MP4。
    func downloadUgoiraMP4(
        id: String,
        outputURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PixivUgoiraMP4Result {
        progress?(0.05)
        let meta = try await ugoiraMeta(id: id)
        try Task.checkCancellation()
        progress?(0.15)

        let primaryZipURL = Self.validHTTPSURL(meta.originalSrc) ?? Self.validHTTPSURL(meta.src)
        guard let primaryZipURL else {
            throw PixivUgoiraError.invalidMeta
        }

        let zipData: Data
        do {
            zipData = try await downloadImage(url: primaryZipURL)
        } catch {
            if let fallbackZipURL = Self.validHTTPSURL(meta.src), fallbackZipURL != primaryZipURL {
                zipData = try await downloadImage(url: fallbackZipURL)
            } else {
                throw error
            }
        }
        try Task.checkCancellation()
        progress?(0.55)

        let totalDuration = meta.frames.reduce(0.0) { $0 + $1.delaySeconds }

        let result = try await Task.detached(priority: .userInitiated) {
            try PixivUgoiraPacker.synthesizeMP4(
                illustID: id,
                zipData: zipData,
                frames: meta.frames,
                outputURL: outputURL,
                progress: progress
            )
        }.value

        try Task.checkCancellation()
        progress?(0.96)

        return PixivUgoiraMP4Result(
            fileURL: outputURL,
            durationSeconds: totalDuration,
            width: result.width,
            height: result.height,
            fileSize: result.fileSize
        )
    }

    private func storeUgoiraPreviewInCache(_ sequence: PixivUgoiraPreviewSequence) {
        let key = sequence.illustID
        ugoiraPreviewCache[key] = sequence
        ugoiraPreviewCacheOrder.removeAll { $0 == key }
        ugoiraPreviewCacheOrder.append(key)
        while ugoiraPreviewCacheOrder.count > maxUgoiraPreviewCacheCount {
            let evicted = ugoiraPreviewCacheOrder.removeFirst()
            ugoiraPreviewCache.removeValue(forKey: evicted)
        }
    }

    // MARK: - HibiAPI / Pixiv App API 代理（参考 pixiv-viewer 开源架构）

    /// 将 Pixiv Web 排行模式 + 作品类型映射为 Pixiv App API（HibiAPI）的 mode 参数
    static func hibiRankingMode(from webMode: String, content: String?) -> String {
        let lower = webMode.lowercased()
        let isManga = content == "manga"
        switch lower {
        case "daily_r18", "day_r18":
            return isManga ? "day_r18_manga" : "day_r18"
        case "weekly_r18", "week_r18":
            return isManga ? "week_r18_manga" : "week_r18"
        case "male_r18", "day_male_r18":
            return "day_male_r18"
        case "female_r18", "day_female_r18":
            return "day_female_r18"
        case "r18g", "week_r18g":
            return "week_r18g"
        case "daily", "day":
            return isManga ? "day_manga" : "day"
        case "weekly", "week":
            return isManga ? "week_manga" : "week"
        case "monthly", "month":
            return isManga ? "month_manga" : "month"
        case "rookie", "week_rookie":
            return isManga ? "week_rookie_manga" : "week_rookie"
        case "original", "week_original":
            return "week_original"
        case "male", "day_male":
            return "day_male"
        case "female", "day_female":
            return "day_female"
        default:
            return lower.contains("r18") ? "day_r18" : "day"
        }
    }

    private func hibiRanking(
        webMode: String,
        page: Int,
        date: String?,
        content: String?,
        hideAI: Bool
    ) async throws -> WallpaperSearchResponse {
        let appMode = Self.hibiRankingMode(from: webMode, content: content)
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "mode", value: appMode),
            URLQueryItem(name: "page", value: "\(max(1, page))")
        ]
        if let date, !date.isEmpty {
            queryItems.append(URLQueryItem(name: "date", value: date))
        }

        let response = try await fetchFromHibiAPI(
            PixivAppIllustListResponse.self,
            path: "/rank",
            queryItems: queryItems
        )

        var items = response.illusts
        if hideAI {
            items = items.filter { $0.illustAiType != 2 }
        }
        if let content {
            switch content {
            case "illust":
                items = items.filter { $0.illustTypeInt == 0 }
            case "manga":
                items = items.filter { $0.illustTypeInt == 1 }
            case "ugoira":
                items = items.filter { $0.illustTypeInt == 2 }
            default:
                break
            }
        }

        let wallpapers = items.map { $0.toWallpaper() }
        let hasMore = (response.nextUrl?.isEmpty == false) || response.illusts.count >= 25
        let meta = WallpaperSearchResponse.Meta(
            query: nil,
            currentPage: page,
            perPage: .int(wallpapers.count),
            total: hasMore ? (page + 1) * max(wallpapers.count, 30) : page * max(wallpapers.count, 1),
            lastPage: hasMore ? page + 1 : page,
            seed: nil
        )
        return WallpaperSearchResponse(meta: meta, data: wallpapers)
    }

    private func hibiSearch(
        word: String,
        page: Int,
        sort: String,
        mode: String,
        workType: PixivWorkType,
        aiType: Int?
    ) async throws -> (WallpaperSearchResponse, relatedTags: [String]) {
        let effectiveWord: String = {
            let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard mode == "r18", !trimmed.isEmpty else { return trimmed }
            let lowered = trimmed.lowercased()
            if lowered.contains("r-18") || lowered.contains("r18") {
                return trimmed
            }
            return "\(trimmed) R-18"
        }()

        let orderParam: String = {
            switch sort {
            case "popular_d", "popular_male_d", "popular_female_d":
                return "popular_desc"
            case "date":
                return "date_asc"
            default:
                return "date_desc"
            }
        }()

        let queryItems: [URLQueryItem] = [
            URLQueryItem(name: "word", value: effectiveWord),
            URLQueryItem(name: "page", value: "\(max(1, page))"),
            URLQueryItem(name: "order", value: orderParam),
            URLQueryItem(name: "mode", value: "partial_match_for_tags")
        ]

        let response = try await fetchFromHibiAPI(
            PixivAppIllustListResponse.self,
            path: "/search",
            queryItems: queryItems
        )

        var items = response.illusts
        if aiType == 1 {
            items = items.filter { $0.illustAiType != 2 }
        }
        switch workType {
        case .illust:
            items = items.filter { $0.illustTypeInt == 0 }
        case .manga:
            items = items.filter { $0.illustTypeInt == 1 }
        case .ugoira:
            items = items.filter { $0.illustTypeInt == 2 }
        case .all:
            break
        }
        if mode == "r18" {
            items = items.filter { $0.xRestrict > 0 }
        } else if mode == "safe" {
            items = items.filter { $0.xRestrict == 0 }
        }

        // 从结果中提取高频关联标签，保持与 Web 搜索一致的相关标签体验
        var tagFreq: [String: Int] = [:]
        let excluded = Set([word.lowercased(), "r-18", "r18", "r-18g"])
        for item in items {
            for tag in item.tags {
                let name = tag.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !excluded.contains(name.lowercased()) else { continue }
                tagFreq[name, default: 0] += 1
            }
        }
        let relatedTags = tagFreq
            .sorted { $0.value > $1.value }
            .prefix(12)
            .map(\.key)

        let wallpapers = items.map { $0.toWallpaper() }
        let hasMore = (response.nextUrl?.isEmpty == false) || response.illusts.count >= 25
        let meta = WallpaperSearchResponse.Meta(
            query: word,
            currentPage: page,
            perPage: .int(wallpapers.count),
            total: hasMore ? (page + 1) * max(wallpapers.count, 30) : page * max(wallpapers.count, 1),
            lastPage: hasMore ? page + 1 : page,
            seed: nil
        )
        return (WallpaperSearchResponse(meta: meta, data: wallpapers), relatedTags: relatedTags)
    }

    private func hibiIllust(id: String) async throws -> PixivAppIllust {
        let response = try await fetchFromHibiAPI(
            PixivAppIllustResponse.self,
            path: "/illust",
            queryItems: [URLQueryItem(name: "id", value: id)]
        )
        return response.illust
    }

    private func hibiUgoiraMeta(id: String) async throws -> PixivUgoiraMetaBody {
        let response = try await fetchFromHibiAPI(
            PixivAppUgoiraMetadataResponse.self,
            path: "/ugoira_metadata",
            queryItems: [URLQueryItem(name: "id", value: id)]
        )
        guard let body = response.ugoiraMetadata.toMetaBody() else {
            throw PixivUgoiraError.invalidMeta
        }
        return body
    }

    /// 通过 HibiAPI 获取画师作品列表（免登录可返回未遮罩的 R-18 作品，且只含插画/动图）
    func hibiUserIllusts(userId: String, page: Int = 1) async throws -> (items: [Wallpaper], hasMore: Bool) {
        let response = try await fetchFromHibiAPI(
            PixivAppIllustListResponse.self,
            path: "/member_illust",
            queryItems: [
                URLQueryItem(name: "id", value: userId),
                URLQueryItem(name: "type", value: "illust"),
                URLQueryItem(name: "page", value: "\(max(1, page))")
            ]
        )
        let items = response.illusts.map { $0.toWallpaper() }
        let hasMore = (response.nextUrl?.isEmpty == false) || response.illusts.count >= 25
        return (items, hasMore)
    }

    private func fetchFromHibiAPI<T: Decodable & Sendable>(
        _ type: T.Type,
        path: String,
        queryItems: [URLQueryItem]
    ) async throws -> T {
        guard !hibiAPIBases.isEmpty else {
            throw NetworkError.invalidResponse
        }

        let start = preferredHibiAPIIndex % hibiAPIBases.count
        var lastError: Error?

        for offset in 0..<hibiAPIBases.count {
            let idx = (start + offset) % hibiAPIBases.count
            let base = hibiAPIBases[idx]
            guard var components = URLComponents(string: base + path) else { continue }
            components.queryItems = queryItems
            guard let url = components.url else { continue }

            await enforceRateLimit()
            do {
                let decoded = try await networkService.fetch(
                    type,
                    from: url,
                    headers: hibiHeaders
                )
                preferredHibiAPIIndex = idx
                return decoded
            } catch {
                lastError = error
                print("⚠️ [PixivService] HibiAPI 实例失败 (\(base)\(path)): \(error.localizedDescription)")
                continue
            }
        }

        throw lastError ?? NetworkError.invalidResponse
    }

    private var hibiHeaders: [String: String] {
        [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15",
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9,ja;q=0.8,en;q=0.7"
        ]
    }

    // MARK: - Private

    /// 默认请求头 — 使用真实浏览器 UA + Referer 避免 403
    /// Accept 字段故意仿 Safari 真实浏览器格式（含 image/* 等），降低 Cloudflare
    /// 把请求识别为脚本的概率；Pixiv 的 JSON API 也接受该 Accept。
    private var defaultHeaders: [String: String] {
        [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15",
            "Referer": "https://www.pixiv.net/",
            "Origin": "https://www.pixiv.net",
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7",
            "Accept-Language": "en-US,en;q=0.9,zh-CN;q=0.8,zh;q=0.7,ja;q=0.6",
            "Accept-Encoding": "gzip, deflate, br",
            "Sec-Fetch-Dest": "document",
            "Sec-Fetch-Mode": "navigate",
            "Sec-Fetch-Site": "same-origin",
            "Sec-Ch-Ua": "\"Chromium\";v=\"130\", \"Not(A:Brand\";v=\"24\"",
            "Sec-Ch-Ua-Mobile": "?0",
            "Sec-Ch-Ua-Platform": "\"macOS\"",
            "Upgrade-Insecure-Requests": "1"
        ]
    }

    /// 限速控制：保证两次请求之间至少有 minimumRequestInterval 间隔
    private func enforceRateLimit() async {
        let elapsed = Date().timeIntervalSince(lastRequestTime)
        if elapsed < minimumRequestInterval {
            let delay = minimumRequestInterval - elapsed
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        lastRequestTime = Date()
    }
}

// MARK: - Pixiv Ugoira 解包与 MP4 合成

enum PixivUgoiraError: Error, LocalizedError {
    case invalidMeta
    case zipExtractionFailed(Int32)
    case unsafeFramePath(String)
    case missingFrame(String)
    case decodeFailed
    case ffmpegNotFound
    case ffmpegFailed(Int32, String)
    case invalidOutput

    var errorDescription: String? {
        switch self {
        case .invalidMeta:
            return t("无法获取 Pixiv 动图帧元数据")
        case .zipExtractionFailed(let code):
            return String(format: t("Pixiv 动图帧包解压失败（exit %@）"), String(code))
        case .unsafeFramePath(let name):
            return String(format: t("Pixiv 动图包含不安全文件路径：%@"), name)
        case .missingFrame(let name):
            return String(format: t("Pixiv 动图缺少帧文件：%@"), name)
        case .decodeFailed:
            return t("Pixiv 动图帧解码失败")
        case .ffmpegNotFound:
            return t("未找到内置 ffmpeg，无法合成动图视频")
        case .ffmpegFailed(let code, _):
            return String(format: t("动图视频合成失败（ffmpeg %@）"), String(code))
        case .invalidOutput:
            return t("合成的动图视频文件无效")
        }
    }
}

struct PixivUgoiraPreviewFrame: @unchecked Sendable {
    let image: CGImage
    let delayMs: Int
}

struct PixivUgoiraPreviewSequence: Sendable {
    let illustID: String
    let frames: [PixivUgoiraPreviewFrame]
    let totalDurationSeconds: Double
}

struct PixivUgoiraMP4Result: Sendable {
    let fileURL: URL
    let durationSeconds: Double
    let width: Int
    let height: Int
    let fileSize: Int64
}

/// 纯逻辑解包、帧解码与内置 ffmpeg MP4 合成工具（App 与 Helper 共用，可离线单测）。
enum PixivUgoiraPacker {
    private static let allowedFrameExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]

    /// 严格校验帧文件名，防止 ZIP 路径穿越或嵌套目录注入。
    static func isSafeFrameFilename(_ name: String) -> Bool {
        guard !name.isEmpty,
              !name.hasPrefix("."),
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains(".."),
              !name.contains("'") else {
            return false
        }
        let ext = (name as NSString).pathExtension.lowercased()
        return allowedFrameExtensions.contains(ext)
    }

    /// 生成 ffmpeg concat demuxer 清单（末尾补写最后一帧 file 行，确保最后一帧 duration 生效）。
    static func buildFFConcatManifest(frames: [PixivUgoiraFrame]) throws -> String {
        guard !frames.isEmpty else {
            throw PixivUgoiraError.invalidMeta
        }
        var lines: [String] = ["ffconcat version 1.0"]
        lines.reserveCapacity(frames.count * 2 + 2)
        for frame in frames {
            guard isSafeFrameFilename(frame.file) else {
                throw PixivUgoiraError.unsafeFramePath(frame.file)
            }
            lines.append("file '\(frame.file)'")
            lines.append(String(format: "duration %.4f", locale: Locale(identifier: "en_US_POSIX"), frame.delaySeconds))
        }
        if let last = frames.last {
            lines.append("file '\(last.file)'")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 定位内置 ffmpeg（优先宿主 App Resources，再查当前 Bundle 与 Debug 源码目录；不回退系统/Homebrew 网络版）。
    static func locateBundledFFmpeg() -> URL {
        let fm = FileManager.default
        for candidate in WaifuXHostBundle.resourceCandidates(named: "ffmpeg") {
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        if let resourceURL = Bundle.main.resourceURL {
            for relative in ["Resources/ffmpeg", "ffmpeg"] {
                let candidate = resourceURL.appendingPathComponent(relative)
                if fm.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        #if DEBUG
        let local = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Services
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Resources/ffmpeg")
        if fm.isExecutableFile(atPath: local.path) {
            return local
        }
        #endif
        return URL(fileURLWithPath: "/nonexistent/waifux-bundled-ffmpeg")
    }

    /// 解压 ZIP 到独立临时目录，并校验每一帧均存在且非符号链接。
    static func extractFrames(
        zipData: Data,
        frames: [PixivUgoiraFrame],
        in stagingDirectory: URL
    ) throws -> (framesDirectory: URL, frameURLs: [URL]) {
        guard !frames.isEmpty else {
            throw PixivUgoiraError.invalidMeta
        }
        for frame in frames {
            guard isSafeFrameFilename(frame.file) else {
                throw PixivUgoiraError.unsafeFramePath(frame.file)
            }
        }

        let fm = FileManager.default
        let zipURL = stagingDirectory.appendingPathComponent("ugoira.zip")
        let framesDir = stagingDirectory.appendingPathComponent("frames", isDirectory: true)
        try fm.createDirectory(at: framesDir, withIntermediateDirectories: true)
        try zipData.write(to: zipURL, options: .atomic)

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-o", "-q", zipURL.path, "-d", framesDir.path]
        unzip.standardOutput = FileHandle.nullDevice
        unzip.standardError = FileHandle.nullDevice
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw PixivUgoiraError.zipExtractionFailed(unzip.terminationStatus)
        }

        let resolvedFramesDir = framesDir.resolvingSymlinksInPath()
        var urls: [URL] = []
        urls.reserveCapacity(frames.count)
        for frame in frames {
            let candidate = framesDir.appendingPathComponent(frame.file).standardizedFileURL
            guard fm.fileExists(atPath: candidate.path) else {
                throw PixivUgoiraError.missingFrame(frame.file)
            }
            let isSymlink = (try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
            guard !isSymlink,
                  candidate.deletingLastPathComponent().resolvingSymlinksInPath() == resolvedFramesDir else {
                throw PixivUgoiraError.unsafeFramePath(frame.file)
            }
            urls.append(candidate)
        }
        return (framesDir, urls)
    }

    /// 解包并解码降采样后的预览帧序列（供详情页定时循环播放）。
    static func buildPreviewSequence(
        illustID: String,
        zipData: Data,
        frames: [PixivUgoiraFrame],
        maxPixelEdge: Int = 1200
    ) throws -> PixivUgoiraPreviewSequence {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("pixiv_ugoira_preview_\(illustID)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let (_, frameURLs) = try extractFrames(zipData: zipData, frames: frames, in: staging)
        // 超长帧数时收紧单帧解码像素边长，控制内存占用
        let effectiveMaxEdge = frames.count > 120 ? min(maxPixelEdge, 840) : maxPixelEdge
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: effectiveMaxEdge
        ]

        var decoded: [PixivUgoiraPreviewFrame] = []
        decoded.reserveCapacity(frameURLs.count)
        var totalDuration = 0.0

        for (index, url) in frameURLs.enumerated() {
            if Task.isCancelled {
                throw CancellationError()
            }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                throw PixivUgoiraError.decodeFailed
            }
            let frame = frames[index]
            decoded.append(PixivUgoiraPreviewFrame(image: image, delayMs: frame.clampedDelayMs))
            totalDuration += frame.delaySeconds
        }

        return PixivUgoiraPreviewSequence(
            illustID: illustID,
            frames: decoded,
            totalDurationSeconds: totalDuration
        )
    }

    /// 解包原画 ZIP 并通过内置 ffmpeg 合成 MP4 写入 `outputURL`。
    static func synthesizeMP4(
        illustID: String,
        zipData: Data,
        frames: [PixivUgoiraFrame],
        outputURL: URL,
        ffmpegURL: URL? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> (width: Int, height: Int, fileSize: Int64) {
        let resolvedFFmpeg = ffmpegURL ?? locateBundledFFmpeg()
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: resolvedFFmpeg.path) else {
            throw PixivUgoiraError.ffmpegNotFound
        }

        let staging = fm.temporaryDirectory
            .appendingPathComponent("pixiv_ugoira_mp4_\(illustID)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let (framesDir, frameURLs) = try extractFrames(zipData: zipData, frames: frames, in: staging)
        progress?(0.70)

        let manifestText = try buildFFConcatManifest(frames: frames)
        let manifestURL = framesDir.appendingPathComponent("frames.txt")
        try manifestText.write(to: manifestURL, atomically: true, encoding: .utf8)

        let rawDims = firstFramePixelDimensions(url: frameURLs[0])
        let evenWidth = max(2, (rawDims.width / 2) * 2)
        let evenHeight = max(2, (rawDims.height / 2) * 2)

        let tempMP4 = staging.appendingPathComponent("output.mp4")

        // 优先使用 macOS VideoToolbox 硬件 H.264；若极端尺寸失败再回退软编 mpeg4
        let attempts: [[String]] = [
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "concat", "-safe", "0", "-i", manifestURL.path,
                "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-c:v", "h264_videotoolbox", "-q:v", "78",
                "-pix_fmt", "yuv420p", "-fps_mode", "vfr",
                "-movflags", "+faststart",
                tempMP4.path
            ],
            [
                "-y", "-hide_banner", "-loglevel", "error",
                "-f", "concat", "-safe", "0", "-i", manifestURL.path,
                "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-c:v", "mpeg4", "-q:v", "3",
                "-pix_fmt", "yuv420p", "-fps_mode", "vfr",
                "-movflags", "+faststart",
                tempMP4.path
            ]
        ]

        var lastCode: Int32 = -1
        var lastStderr = ""
        var encoded = false

        for args in attempts {
            try? fm.removeItem(at: tempMP4)
            let (code, stderrText) = try runFFmpeg(executable: resolvedFFmpeg, arguments: args)
            if code == 0, isValidMP4File(at: tempMP4) {
                encoded = true
                break
            }
            lastCode = code
            lastStderr = stderrText
        }

        guard encoded else {
            throw PixivUgoiraError.ffmpegFailed(lastCode, lastStderr)
        }
        progress?(0.92)

        let destinationDir = outputURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: destinationDir.path) {
            try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        try fm.moveItem(at: tempMP4, to: outputURL)

        let attrs = try fm.attributesOfItem(atPath: outputURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, isValidMP4File(at: outputURL) else {
            throw PixivUgoiraError.invalidOutput
        }
        return (evenWidth, evenHeight, size)
    }

    private static func runFFmpeg(executable: URL, arguments: [String]) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stderr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus, stderr)
    }

    private static func firstFramePixelDimensions(url: URL) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return (1920, 1080)
        }
        return (w, h)
    }

    static func isValidMP4File(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = handle.readData(ofLength: 16)
        return head.count >= 8 && head[4..<8] == Data("ftyp".utf8)
    }
}
