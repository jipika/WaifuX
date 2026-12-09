import Foundation
import SwiftSoup

// MARK: - LiveWallpapers4Free 数据模型

struct LiveWallpapers4FreeCategory: Hashable, Codable, Identifiable {
    let id: Int
    let name: String
    let slug: String
}

struct LiveWallpapers4FreeListPage: Equatable {
    let items: [MediaItem]
    let hasMore: Bool
    let totalPages: Int?
}

extension LiveWallpapers4FreeCategory {
    /// 博客文章公告分类 ID（非视频壁纸，列表查询时排除）
    static let blogPostsCategoryID = 5066

    /// 精选主分类（按站点内容量与桌面常用度排序）
    static let allCategories: [LiveWallpapers4FreeCategory] = [
        LiveWallpapers4FreeCategory(id: 4,    name: "Anime",          slug: "anime-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 9,    name: "Fantasy",        slug: "fantasy-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 1,    name: "Games",          slug: "games-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 70,   name: "4K",             slug: "4k"),
        LiveWallpapers4FreeCategory(id: 4237, name: "8K",             slug: "8k-7680x4320"),
        LiveWallpapers4FreeCategory(id: 4685, name: "UltraWide",      slug: "qhd-ultrawide-3440x1440"),
        LiveWallpapers4FreeCategory(id: 15,   name: "Movies & TV",    slug: "movies-tv-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 3,    name: "Abstract",       slug: "abstract-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 7,    name: "3D",             slug: "3d-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 8,    name: "Sci-Fi",         slug: "sci-fi-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 5,    name: "Nature",         slug: "nature-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 14,   name: "Cars",           slug: "cars-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 10,   name: "Technology",     slug: "technology-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 11,   name: "Animals",        slug: "animals-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 13,   name: "People",         slug: "people-live-wallpapers"),
        LiveWallpapers4FreeCategory(id: 6,    name: "World",          slug: "world-live-wallpapers"),
    ]

    /// 纯分辨率/屏幕形态分类 ID（提取主题分类名时跳过）
    static let resolutionCategoryIDs: Set<Int> = [70, 125, 855, 4237, 4685, 5832, 6334, 6612]

    /// 分类 ID → 主题名称快速映射
    static let themeNameByID: [Int: String] = {
        var map: [Int: String] = [:]
        for cat in allCategories where !resolutionCategoryIDs.contains(cat.id) {
            map[cat.id] = cat.name
        }
        map[12] = "Holidays"
        return map
    }()
}

// MARK: - WordPress REST API 容错 DTO

private struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct IgnoredElement: Decodable {}

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        while !container.isAtEnd {
            if let value = try? container.decode(Element.self) {
                decoded.append(value)
            } else {
                _ = try? container.decode(IgnoredElement.self)
            }
        }
        self.elements = decoded
    }
}

struct WPPostDTO: Decodable {
    struct RenderedText: Decodable {
        let rendered: String
    }

    let id: Int
    let date: String?
    let slug: String
    let link: String
    let title: RenderedText
    let content: RenderedText
    let excerpt: RenderedText?
    let categories: [Int]?
    let featuredMedia: Int?

    enum CodingKeys: String, CodingKey {
        case id, date, slug, link, title, content, excerpt, categories
        case featuredMedia = "featured_media"
    }
}

private struct WPMediaItemDTO: Decodable {
    let id: Int
    let sourceURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case sourceURL = "source_url"
    }
}

// MARK: - LiveWallpapers4Free 服务

/// LiveWallpapers4Free.com 动态壁纸源服务
///
/// 基于公开 WordPress REST API (`/wp-json/wp/v2/posts`)，通过 `_fields` 裁剪掉庞大的 Yoast SEO 与
/// `_embed` 冗余负载（20 条仅 ~7KB gzip）。单次列表请求即可拿到标题、封面、轻量预览 MP4 及
/// HD/2K/4K/8K 多清晰度 `/download/<id>/` 直链；若个别帖子正文缺封面，则自动合并一次批量
/// `/wp-json/wp/v2/media?include=...` 补齐。
actor LiveWallpapers4FreeService {
    static let shared = LiveWallpapers4FreeService()

    static let sourceDisplayName = "LiveWallpapers4Free"
    static let idPrefix = "lw4f_"
    private static let postsAPIBase = "https://livewallpapers4free.com/wp-json/wp/v2/posts"
    private static let mediaAPIBase = "https://livewallpapers4free.com/wp-json/wp/v2/media"
    private static let postFields = "id,date,slug,link,title,content,excerpt,categories,featured_media"
    private static let defaultPerPage = 20
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    private var listCache: [String: LiveWallpapers4FreeListPage] = [:]
    private var detailCache: [String: MediaItem] = [:]

    // MARK: - 识别工具

    nonisolated static func isLiveWallpapers4FreeItem(_ item: MediaItem) -> Bool {
        if item.id.hasPrefix(idPrefix) || item.slug.hasPrefix(idPrefix) {
            return true
        }
        if item.sourceName.caseInsensitiveCompare(sourceDisplayName) == .orderedSame {
            return true
        }
        if let host = item.pageURL.host?.lowercased(), host.contains("livewallpapers4free.com") {
            return true
        }
        return false
    }

    nonisolated static func isLiveWallpapers4FreeURL(_ urlString: String) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "livewallpapers4free.com" || host.hasSuffix(".livewallpapers4free.com")
    }

    // MARK: - 公开查询接口

    func fetchHome(page: Int = 1, perPage: Int = defaultPerPage) async throws -> LiveWallpapers4FreeListPage {
        try await fetchCategory(categoryID: nil, page: page, perPage: perPage)
    }

    func fetchCategory(categoryID: Int?, page: Int = 1, perPage: Int = defaultPerPage) async throws -> LiveWallpapers4FreeListPage {
        let safePage = max(1, page)
        let cacheKey = "cat:\(categoryID.map(String.init) ?? "all"):p:\(safePage):n:\(perPage)"
        if let cached = listCache[cacheKey] {
            return cached
        }

        var queryItems = [
            URLQueryItem(name: "per_page", value: String(perPage)),
            URLQueryItem(name: "page", value: String(safePage)),
            URLQueryItem(name: "categories_exclude", value: String(LiveWallpapers4FreeCategory.blogPostsCategoryID)),
            URLQueryItem(name: "_fields", value: Self.postFields),
        ]
        if let categoryID {
            queryItems.append(URLQueryItem(name: "categories", value: String(categoryID)))
        }

        let result = try await fetchPosts(queryItems: queryItems, page: safePage)
        listCache[cacheKey] = result
        for item in result.items {
            detailCache[item.id] = item
        }
        return result
    }

    func search(query: String, page: Int = 1, perPage: Int = defaultPerPage) async throws -> LiveWallpapers4FreeListPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try await fetchHome(page: page, perPage: perPage)
        }

        let safePage = max(1, page)
        let cacheKey = "search:\(trimmed.lowercased()):p:\(safePage):n:\(perPage)"
        if let cached = listCache[cacheKey] {
            return cached
        }

        let queryItems = [
            URLQueryItem(name: "search", value: trimmed),
            URLQueryItem(name: "per_page", value: String(perPage)),
            URLQueryItem(name: "page", value: String(safePage)),
            URLQueryItem(name: "categories_exclude", value: String(LiveWallpapers4FreeCategory.blogPostsCategoryID)),
            URLQueryItem(name: "_fields", value: Self.postFields),
        ]

        let result = try await fetchPosts(queryItems: queryItems, page: safePage)
        listCache[cacheKey] = result
        for item in result.items {
            detailCache[item.id] = item
        }
        return result
    }

    func fetchDetail(for item: MediaItem) async throws -> MediaItem {
        if let cached = detailCache[item.id], !cached.downloadOptions.isEmpty {
            return cached
        }

        if item.id.hasPrefix(Self.idPrefix),
           let numericID = Int(item.id.dropFirst(Self.idPrefix.count)) {
            if let fetched = try await fetchSinglePost(byID: numericID) {
                detailCache[fetched.id] = fetched
                return fetched
            }
        }

        if let fetched = try? await fetchDetail(url: item.pageURL) {
            detailCache[fetched.id] = fetched
            return fetched
        }
        return item
    }

    func fetchDetail(url: URL) async throws -> MediaItem {
        guard let host = url.host?.lowercased(), host.contains("livewallpapers4free.com") else {
            throw NetworkError.invalidURL
        }

        let slug = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        guard !slug.isEmpty else {
            throw NetworkError.invalidURL
        }

        let queryItems = [
            URLQueryItem(name: "slug", value: slug),
            URLQueryItem(name: "_fields", value: Self.postFields),
        ]
        let page = try await fetchPosts(queryItems: queryItems, page: 1)
        guard let first = page.items.first else {
            throw NetworkError.invalidResponse
        }
        detailCache[first.id] = first
        return first
    }

    func clearCache() {
        listCache.removeAll()
        detailCache.removeAll()
    }

    // MARK: - 网络与解析

    private func fetchSinglePost(byID id: Int) async throws -> MediaItem? {
        var components = URLComponents(string: "\(Self.postsAPIBase)/\(id)")
        components?.queryItems = [URLQueryItem(name: "_fields", value: Self.postFields)]
        guard let url = components?.url else { throw NetworkError.invalidURL }

        let (data, httpResponse) = try await performGET(url: url)
        guard (200...299).contains(httpResponse.statusCode) else {
            throw NetworkError.httpError(httpResponse.statusCode)
        }
        let dto = try JSONDecoder().decode(WPPostDTO.self, from: data)
        var fallbackThumbs: [Int: URL] = [:]
        if Self.extractPosterImageURL(from: dto.content.rendered) == nil,
           let mediaID = dto.featuredMedia, mediaID > 0 {
            fallbackThumbs = (try? await fetchMediaURLs(ids: [mediaID])) ?? [:]
        }
        return Self.parsePost(dto, fallbackMediaURLs: fallbackThumbs)
    }

    private func fetchPosts(queryItems: [URLQueryItem], page: Int) async throws -> LiveWallpapers4FreeListPage {
        var components = URLComponents(string: Self.postsAPIBase)
        components?.queryItems = queryItems
        guard let url = components?.url else {
            throw NetworkError.invalidURL
        }

        let (data, httpResponse) = try await performGET(url: url)

        // WordPress 分页超出总页数时返回 400 (rest_post_invalid_page_number)，按空末页处理
        if httpResponse.statusCode == 400, page > 1 {
            return LiveWallpapers4FreeListPage(items: [], hasMore: false, totalPages: page - 1)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw NetworkError.httpError(httpResponse.statusCode)
        }

        let totalPages = httpResponse.value(forHTTPHeaderField: "X-WP-TotalPages").flatMap(Int.init)
        let dtos = try JSONDecoder().decode(LossyDecodableArray<WPPostDTO>.self, from: data).elements

        // 仅对正文缺失封面的帖子批量补拉 featured_media（绝大多数帖子正文自带 poster，零额外请求）
        let missingMediaIDs = Array(Set(dtos.compactMap { dto -> Int? in
            guard Self.extractPosterImageURL(from: dto.content.rendered) == nil,
                  let mediaID = dto.featuredMedia, mediaID > 0 else {
                return nil
            }
            return mediaID
        }))
        let fallbackMediaURLs: [Int: URL]
        if !missingMediaIDs.isEmpty {
            fallbackMediaURLs = (try? await fetchMediaURLs(ids: missingMediaIDs)) ?? [:]
        } else {
            fallbackMediaURLs = [:]
        }

        let items = dtos.compactMap { Self.parsePost($0, fallbackMediaURLs: fallbackMediaURLs) }
        let hasMore: Bool
        if let totalPages {
            hasMore = page < totalPages
        } else {
            hasMore = !dtos.isEmpty
        }

        return LiveWallpapers4FreeListPage(items: items, hasMore: hasMore, totalPages: totalPages)
    }

    private func fetchMediaURLs(ids: [Int]) async throws -> [Int: URL] {
        guard !ids.isEmpty else { return [:] }
        var components = URLComponents(string: Self.mediaAPIBase)
        components?.queryItems = [
            URLQueryItem(name: "include", value: ids.map(String.init).joined(separator: ",")),
            URLQueryItem(name: "per_page", value: String(min(ids.count, 100))),
            URLQueryItem(name: "_fields", value: "id,source_url"),
        ]
        guard let url = components?.url else { return [:] }

        let (data, httpResponse) = try await performGET(url: url)
        guard (200...299).contains(httpResponse.statusCode) else { return [:] }
        let items = (try? JSONDecoder().decode(LossyDecodableArray<WPMediaItemDTO>.self, from: data).elements) ?? []
        var result: [Int: URL] = [:]
        for media in items {
            if let raw = media.sourceURL, let parsed = URL(string: raw) {
                result[media.id] = parsed
            }
        }
        return result
    }

    private func performGET(url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }
        return (data, httpResponse)
    }

    // MARK: - Post → MediaItem 转换（纯函数，便于离线测试）

    nonisolated static func parsePost(_ dto: WPPostDTO, fallbackMediaURLs: [Int: URL] = [:]) -> MediaItem? {
        guard let pageURL = URL(string: dto.link) else { return nil }

        let contentHTML = dto.content.rendered
        let previewVideoURL = extractPreviewVideoURL(from: contentHTML)
        var downloadOptions = extractDownloadOptions(from: contentHTML)

        // 过滤纯博客文章（既无 /download/ 链接也无预览视频）
        if downloadOptions.isEmpty {
            if let preview = previewVideoURL {
                downloadOptions = [
                    MediaDownloadOption(
                        label: "HD",
                        fileSizeLabel: "",
                        detailText: "1920x1080 mp4",
                        remoteURL: preview
                    )
                ]
            } else {
                return nil
            }
        }

        // 封面图：优先正文 poster / img，缺失时用批量 media 查询兜底
        let posterURL = extractPosterImageURL(from: contentHTML)
            ?? dto.featuredMedia.flatMap { fallbackMediaURLs[$0] }
        guard let resolvedCover = posterURL else {
            return nil
        }

        // 标题与简介去 HTML 实体
        let cleanTitle = unescapeHTML(dto.title.rendered)
        let summaryText = dto.excerpt?.rendered
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = summaryText.flatMap { $0.isEmpty ? nil : unescapeHTML($0) }

        // 分类名与标签（由本地分类映射表生成，免除 _embed 开销）
        let categoryIDs = dto.categories ?? []
        let primaryCategory = categoryIDs.compactMap { LiveWallpapers4FreeCategory.themeNameByID[$0] }.first
        var tags: [String] = []
        for catID in categoryIDs {
            if let cat = LiveWallpapers4FreeCategory.allCategories.first(where: { $0.id == catID }),
               !tags.contains(cat.name) {
                tags.append(cat.name)
            }
        }

        let bestOption = downloadOptions.max { lhs, rhs in
            lhs.qualityRank < rhs.qualityRank
        }
        let resolutionLabel = bestOption?.label ?? "HD"
        let exactResolution = bestOption?.resolutionText

        let createdAt = dto.date.flatMap(parseWordPressDate)
        let effectivePreview = previewVideoURL ?? downloadOptions.last?.remoteURL
        let fallbackPreview: URL? = {
            guard previewVideoURL != nil else { return nil }
            return downloadOptions.last?.remoteURL
        }()

        return MediaItem(
            slug: "\(idPrefix)\(dto.id)",
            title: cleanTitle.isEmpty ? dto.slug : cleanTitle,
            pageURL: pageURL,
            thumbnailURL: resolvedCover,
            resolutionLabel: resolutionLabel,
            collectionTitle: primaryCategory,
            summary: cleanSummary,
            previewVideoURL: effectivePreview,
            previewVideoFallbackURL: fallbackPreview,
            posterURL: resolvedCover,
            tags: tags,
            exactResolution: exactResolution,
            durationSeconds: nil,
            downloadOptions: downloadOptions,
            sourceName: sourceDisplayName,
            createdAt: createdAt
        )
    }

    nonisolated static func extractPosterImageURL(from html: String) -> URL? {
        let patterns = [
            #"poster=["'](https?://[^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']"#,
            #"<img\b[^>]*src=["'](https?://livewallpapers4free\.com/wp-content/uploads/[^"']+\.(?:jpg|jpeg|png|webp)(?:\?[^"']*)?)["']"#,
        ]
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            if let match = regex.firstMatch(in: html, options: [], range: nsRange),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: html),
               let url = URL(string: String(html[range])) {
                return url
            }
        }
        return nil
    }

    nonisolated static func extractPreviewVideoURL(from html: String) -> URL? {
        let pattern = #"https?://[^\s"'<>]+\.(?:mp4|webm)(?:\?[^\s"'<>]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        let matches = regex.matches(in: html, options: [], range: nsRange)
        for match in matches {
            guard let range = Range(match.range, in: html) else { continue }
            let raw = String(html[range])
            if let url = URL(string: raw) {
                return url
            }
        }
        return nil
    }

    nonisolated static func extractDownloadOptions(from html: String) -> [MediaDownloadOption] {
        let pattern = #"<a\b[^>]*href=["'](https?://livewallpapers4free\.com/download/[^"']+)["'][^>]*>(.*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }

        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        let matches = regex.matches(in: html, options: [], range: nsRange)

        var seenURLs = Set<String>()
        var options: [MediaDownloadOption] = []

        for match in matches {
            guard match.numberOfRanges >= 3,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let labelRange = Range(match.range(at: 2), in: html) else {
                continue
            }

            let href = String(html[hrefRange])
            guard seenURLs.insert(href).inserted,
                  let url = URL(string: href) else {
                continue
            }

            let rawLabel = String(html[labelRange])
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanedLabel = unescapeHTML(rawLabel)
            let (qualityLabel, detailText) = classifyQuality(from: cleanedLabel)

            options.append(
                MediaDownloadOption(
                    label: qualityLabel,
                    fileSizeLabel: "",
                    detailText: detailText,
                    remoteURL: url
                )
            )
        }

        var uniqueByLabel: [String: MediaDownloadOption] = [:]
        for option in options {
            if uniqueByLabel[option.label] == nil {
                uniqueByLabel[option.label] = option
            }
        }

        return uniqueByLabel.values.sorted { lhs, rhs in
            if lhs.qualityRank != rhs.qualityRank {
                return lhs.qualityRank > rhs.qualityRank
            }
            return lhs.label < rhs.label
        }
    }

    nonisolated static func classifyQuality(from text: String) -> (label: String, detailText: String) {
        let lower = text.lowercased()
        if lower.contains("8k") || lower.contains("7680") {
            return ("8K", "7680x4320 mp4")
        }
        if lower.contains("5k2k") || lower.contains("5120x2160") || lower.contains("5984x2560") {
            return ("5K UltraWide", "5120x2160 mp4")
        }
        if lower.contains("dqhd") || lower.contains("5120x1440") {
            return ("DQHD UltraWide", "5120x1440 mp4")
        }
        if lower.contains("ultrawide") || lower.contains("ultra-wide") || lower.contains("3440") {
            return ("UltraWide", "3440x1440 mp4")
        }
        if lower.contains("dual") || lower.contains("3840x1080") {
            return ("Dual Screen", "3840x1080 mp4")
        }
        if lower.contains("4k") || lower.contains("3840") || lower.contains("2160") {
            return ("4K", "3840x2160 mp4")
        }
        if lower.contains("2k") || lower.contains("2560") || lower.contains("1440") || lower.contains("qhd") {
            return ("2K", "2560x1440 mp4")
        }
        if lower.contains("hd") || lower.contains("1080") || lower.contains("1920") {
            return ("HD", "1920x1080 mp4")
        }
        return ("HD", "1920x1080 mp4")
    }

    nonisolated private static func unescapeHTML(_ text: String) -> String {
        if let decoded = try? Entities.unescape(text) {
            return decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func parseWordPressDate(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: raw) {
            return date
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.date(from: raw)
    }
}
