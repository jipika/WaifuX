import Foundation
import SwiftSoup

// MARK: - VSThemes 数据模型

/// 列表卡片（`figure.shorty`）解析结果。
struct VSThemesListItem: Hashable, Codable {
    let detailURL: URL
    let title: String
    let thumbnailURL: URL?
    /// 站点签名视频预览（webm 主源）。
    let previewWebMURL: URL?
    /// 签名视频预览 mp4 备源。
    let previewMP4URL: URL?
    let author: String?
    let viewCountText: String?
    let commentCountText: String?
    /// DLE 文章 id（URL 中 `{id}-{slug}.html`）。
    let newsID: String?
    /// 列表级 NSFW 标记：封面 path 含 nsfw 段（nova/{size}/nsfw…/）。
    let nsfw: Bool
}

/// 文件清单条目（`.tSnap`）。
struct VSThemesFileEntry: Hashable, Codable {
    let name: String
    let sizeText: String
}

/// 详情页解析结果。
struct VSThemesDetail: Hashable, Codable {
    let pageURL: URL
    let title: String
    let description: String?
    /// Steam Workshop id（meta description 前缀 "Steam workshop {id}"）。
    let workshopID: String?
    let posterURL: URL?
    let files: [VSThemesFileEntry]
    /// 下载按钮 hash（`[data-download]`，一次性）。
    let downloadHash: String?
    /// 镜像节点号（`[data-download-node]`）。
    let downloadNode: Int
    /// 详情级 NSFW 标记（Age rating 18+ / Availability: NSFW / nsfw-download / 封面 nsfw）。
    let isNSFW: Bool
    /// NSFW 下载门锁：仅当按钮带 `disabled` 或存在 `.image-censor` 登录墙时为真（解锁后仅留 `nsfw-download` 可正常下载）。
    let nsfwLocked: Bool
    /// 备链下载页（「Did not download」`data-href=/…/dnew/{id}.html`）。
    let alternateDownloadPageURL: URL?
    /// 诊断字段：下载按钮是否带 `disabled` 类。
    let buttonDisabled: Bool
    /// 诊断字段：页面是否存在 `.image-censor` 遮罩。
    let hasImageCensor: Bool
    /// 诊断字段：页面内 `userid`（0 或 nil 表示游客）。
    let pageUserID: Int?
    /// 推断出的壁纸类型（`Scene` / `Video` / `Web`，由 `.tSnap` 文件清单与信息表推断）。
    let wallpaperType: String?
    /// 精确分辨率（`<ul class="font-small">` 中 `Resolution` 行，如 `"2560x1440"`）。
    let resolution: String?
    /// 帧率（`Frame rate` 行，如 `"60 FPS"`）。
    let frameRate: String?
    /// 视频时长秒数（`Duration` 行，如 `"30 sec."` → `30`）。
    let durationSeconds: Double?
    /// 压缩包大小原文（`Size` 行，如 `"56.86 Mb"`）。
    let sizeText: String?
    /// 分类名称（`Category` 行，如 `"Anime"`）。
    let category: String?
    /// 浏览次数原文（`Views` 行，如 `"37 056"`）。
    let viewCountText: String?
    /// 作者名（详情页存在 `[data-author]` 时提取）。
    let author: String?
}

/// 移动端竖屏视频壁纸列表项（`/en/mobile` 的 `verticalGridJSON` / `figure.verticalItem`）。
struct VSThemesMobileItem: Hashable, Codable, Sendable {
    let id: Int
    let detailURL: URL
    let title: String
    let photoURL: URL?
    let videoWebMURL: URL?
    let videoMP4URL: URL?
    let adult: Bool
}

/// 移动端竖屏视频壁纸详情（`/en/mobile/{id}` 的 `verticalFullJSON`）。
struct VSThemesMobileDetail: Hashable, Codable, Sendable {
    let id: Int
    let pageURL: URL
    let title: String
    let photoURL: URL?
    let videoWebMURL: URL?
    let videoMP4URL: URL?
    let author: String?
    let viewsCount: Int?
    let resolution: String?
    let sizeText: String?
    let fps: String?
    let durationSeconds: Double?
    let adult: Bool
}

// MARK: - 解析器（纯函数，可离线单测）

enum VSThemesParser {
    static let siteOrigin = "https://vsthemes.org"

    /// 18 个壁纸分类 slug（与站点 `/wallpapers/{slug}/` 对应）。
    static let categorySlugs: [String] = [
        "anime", "games", "girl", "cars", "abstract", "nature", "space", "music",
        "fantasy", "cities", "animals", "minimal", "computer", "cartoons",
        "films", "other", "memes",
    ]

    /// NSFW 高频真实服务端分类（站点无独立 `/nsfw/` 或 `?nsfw=1` 参数，「全部 + NSFW」按此顺序轮转聚合拉取）。
    static let nsfwAggregateCategorySlugs: [String] = [
        "girl", "anime", "games", "fantasy",
    ]

    /// 设备筛选（PC 端 Wallpaper Engine 镜像 vs 移动端竖屏动态视频壁纸）。
    enum DeviceKind: String, CaseIterable, Identifiable, Hashable, Sendable {
        case pc
        case mobile
        var id: String { rawValue }
        var title: String { self == .pc ? t("vsthemes.device.pc") : t("vsthemes.device.mobile") }
        var icon: String { self == .pc ? "desktopcomputer" : "iphone" }
    }

    /// 移动端排序（对应 `/en/mobile`、`/en/mobile/new`、`/en/mobile/best`）。
    enum MobileSort: String, CaseIterable, Identifiable, Hashable, Sendable {
        case all, new, best
        var id: String { rawValue }
        var pathSuffix: String {
            switch self {
            case .all: return ""
            case .new: return "/new"
            case .best: return "/best"
            }
        }
        var title: String {
            switch self {
            case .all: return t("vsthemes.sort.relevance")
            case .new: return t("vsthemes.sort.recent")
            case .best: return t("vsthemes.mobileSort.best")
            }
        }
        var menuTitle: String { title }
    }

    enum ParseError: Error, LocalizedError {
        case invalidHTML
        case emptyList

        var errorDescription: String? {
            switch self {
            case .invalidHTML: return "VSThemes HTML 解析失败"
            case .emptyList: return "VSThemes 列表为空（可能盾页或改版）"
            }
        }
    }

    // MARK: 列表 / 搜索

    /// 解析列表页（分类页 / 搜索页共用卡片结构）。
    static func parseList(html: String, baseURL: URL) throws -> (items: [VSThemesListItem], nextPage: URL?) {
        guard !isChallengePage(html: html) else { throw ParseError.invalidHTML }
        let document = try SwiftSoup.parse(html, baseURL.absoluteString)
        let cards = try document.select("figure.shorty")
        var items: [VSThemesListItem] = []
        var seen = Set<String>()
        for card in cards {
            guard let link = try? card.select("a.shorty-img").first(),
                  let href = try? link.attr("href"),
                  let detailURL = absoluteURL(href, base: baseURL),
                  detailURL.path.contains("/wallpapers/") else { continue }
            let key = detailURL.absoluteString
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            let title = (try? link.attr("title"))?
                .replacingOccurrences(of: "Live wallpaper «", with: "")
                .replacingOccurrences(of: "»", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                ?? (try? card.select("figcaption").text()) ?? ""
            let thumb = (try? card.select("img").first()?.attr("src")).flatMap { absoluteURL($0, base: baseURL) }
            let webm = (try? link.attr("data-shortyvideo-url")).flatMap { absoluteURL($0, base: baseURL) }
            let mp4 = (try? link.attr("data-shortyvideo-mp4")).flatMap { absoluteURL($0, base: baseURL) }
            let author = try? card.select("[data-author]").first()?.attr("data-author")
            let views = statistic(in: card, title: "Views")
            let comments = statistic(in: card, title: "Comments")
            let newsID = newsID(from: detailURL)
            let hasNSFWMarker = (thumb?.path.lowercased().contains("/nsfw") ?? false)
                || (webm?.path.lowercased().contains("/nsfw") ?? false)
                || (mp4?.path.lowercased().contains("/nsfw") ?? false)
                || card.hasClass("filter-adult")
                || link.hasClass("filter-adult")
                || ((try? !card.select(".filter-adult, use[href='#ip_adult'], .fresh-adult, .image-censor, [data-nsfw], [nsfw-download]").isEmpty()) ?? false)
            items.append(VSThemesListItem(
                detailURL: detailURL,
                title: title.isEmpty ? (newsID ?? key) : title,
                thumbnailURL: thumb,
                previewWebMURL: webm,
                previewMP4URL: mp4,
                author: author?.isEmpty == false ? author : nil,
                viewCountText: views,
                commentCountText: comments,
                newsID: newsID,
                nsfw: hasNSFWMarker
            ))
        }
        let rawNext = (try? document.select("a.nextpage").first()?.attr("href"))
            .flatMap { absoluteURL($0, base: baseURL) }
        // 防止站点 nextpage 指回当前页导致无限翻页循环
        let next: URL? = {
            guard let candidate = rawNext else { return nil }
            let candNorm = candidate.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let baseNorm = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard candNorm != baseNorm else { return nil }
            return candidate
        }()
        return (items, next)
    }

    /// 搜索 URL（站点表单 `GET /en/search?q=…&cat=30&special=0`，minlength 3；
    /// `cat=30` 限定 Live Wallpaper 区；翻页使用 `&cstart={page}`，实测确认）。
    static func searchURL(query: String, page: Int, categorySlug: String? = nil) -> URL? {
        var components = URLComponents(string: siteOrigin + "/en/search")
        var queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "cat", value: String(searchCategoryID(for: categorySlug))),
            URLQueryItem(name: "special", value: "0"),
        ]
        if page > 1 {
            queryItems.append(URLQueryItem(name: "cstart", value: String(page)))
        }
        components?.queryItems = queryItems
        return components?.url
    }

    /// Live Wallpaper 分类在站点搜索中的 `cat` id（默认 30 = Live Wallpaper 全区）。
    static func searchCategoryID(for slug: String?) -> Int {
        guard let slug else { return 30 }
        switch slug {
        case "abstract": return 34
        case "anime": return 35
        case "cities": return 36
        case "girl": return 37
        case "animals": return 38
        case "games": return 39
        case "space": return 40
        case "cars": return 41
        case "music": return 42
        case "cartoons": return 43
        case "nature": return 44
        case "computer": return 46
        case "fantasy": return 47
        case "other": return 48
        case "films": return 52
        case "minimal": return 53
        case "memes": return 103
        default: return 30
        }
    }

    /// 站点排序选项（DLE news_set_sort：score=Relevance / date=Most recent）。
    enum Sort: String, CaseIterable, Identifiable, Hashable {
        case relevance, recent
        var id: String { rawValue }
        var dleField: String { self == .relevance ? "score" : "date" }
        var title: String { self == .relevance ? t("vsthemes.sort.relevance") : t("vsthemes.sort.recent") }
        var menuTitle: String { title }
    }

    /// 分类列表 URL（带规范尾部斜杠，避免 DLE 301 重定向回首页/第一页）。
    static func categoryURL(slug: String?, page: Int) -> URL? {
        let path = slug.map { "/en/wallpapers/\($0)/" } ?? "/en/wallpapers/"
        if page <= 1 {
            return URL(string: siteOrigin + path)
        }
        return URL(string: "\(siteOrigin)\(path)page/\(page)/")
    }

    // MARK: 详情

    static func parseDetail(html: String, pageURL: URL) throws -> VSThemesDetail {
        guard !isChallengePage(html: html) else { throw ParseError.invalidHTML }
        let document = try SwiftSoup.parse(html, pageURL.absoluteString)

        let metaDescription = (try? document.select("meta[name=description]").first()?.attr("content")) ?? ""
        let ogDescription = (try? document.select("meta[property=og:description]").first()?.attr("content")) ?? ""

        let title = (try? document.select("h1").first()?.text()) ?? ""
        let poster = (try? document.select("figure.post-preview img").first()?.attr("src"))
            .flatMap { absoluteURL($0, base: pageURL) }

        var files: [VSThemesFileEntry] = []
        if let entries = try? document.select(".tSnap li") {
            for entry in entries {
                let name = (try? entry.select(".tSnapName").text()) ?? ""
                let size = (try? entry.select(".tSnapSize").text()) ?? ""
                if !name.isEmpty { files.append(VSThemesFileEntry(name: name, sizeText: size)) }
            }
        }

        let workshopID = extractWorkshopID(
            metaDescription: metaDescription,
            ogDescription: ogDescription,
            html: html,
            files: files
        )

        // 解析详情页信息表（<ul class="font-small">），同时兼容图标 #ip_* 与英/俄文标签名。
        var resolution: String?
        var frameRate: String?
        var durationSeconds: Double?
        var sizeText: String?
        var category: String?
        var viewCountText: String?
        if let infoRows = try? document.select("ul.font-small li") {
            for row in infoRows {
                let iconHref = ((try? row.select("use").first()?.attr("href")) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let label = ((try? row.select("> span").first()?.text()) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let rawValue = ((try? row.select(".sla").last()?.text()) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawValue.isEmpty else { continue }

                if iconHref == "#ip_aspect" || label.contains("resolution") || label.contains("разрешен") {
                    if resolution == nil { resolution = rawValue }
                } else if iconHref == "#ip_speed" || label.contains("frame rate") || label.contains("кадр") || label.contains("fps") {
                    if frameRate == nil { frameRate = rawValue }
                } else if iconHref == "#ip_duration" || label.contains("duration") || label.contains("длительност") {
                    if durationSeconds == nil { durationSeconds = parseDurationSeconds(rawValue) }
                } else if iconHref == "#ip_size" || label == "size" || label.contains("размер") {
                    if sizeText == nil { sizeText = rawValue }
                } else if iconHref == "#ip_folder" || label.contains("category") || label.contains("категор") {
                    if category == nil { category = rawValue }
                } else if iconHref == "#ip_eye" || label.contains("views") || label.contains("просмотр") {
                    if viewCountText == nil { viewCountText = rawValue }
                }
            }
        }

        let author = ((try? document.select("[data-author]").first()?.attr("data-author")) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let wallpaperType = inferWallpaperType(
            files: files,
            durationSeconds: durationSeconds,
            frameRate: frameRate
        )

        // 优先选取 PC zip 主下载按钮（排除带 data-download-mpkg 的 Android 按钮）。
        let button = (try? document.select("[data-download]:not([data-download-mpkg])").first())
            ?? (try? document.select("[data-download]").first())
        let hash = try? button?.attr("data-download")
        let node = Int((try? button?.attr("data-download-node")) ?? "1") ?? 1
        let disabled = button?.hasClass("disabled") ?? false
        let nsfwAttr = button?.hasAttr("nsfw-download") ?? false
        let hasAdultBadge = ((try? !document.select(".fresh-adult, use[href='#ip_adult']").isEmpty()) ?? false)
        let hasImageCensor = ((try? !document.select(".image-censor").isEmpty()) ?? false)
        let hasNSFWAvailability = html.contains(">NSFW</b>") || html.contains(">NSFW</span>")
        let isNSFW = nsfwAttr || hasAdultBadge || hasImageCensor || hasNSFWAvailability || (poster?.path.lowercased().contains("/nsfw") ?? false)
        let pageUserID = parseUserID(html: html)
        let hasValidHash = (hash?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        // 仅当站方明确给下载按钮加了 `disabled`，或无有效下载 hash 且页面被年龄墙遮罩时才锁定；
        // 只要主按钮未禁用且存在有效 data-download hash，不人为拦截，放行点击取链。
        let nsfwLocked = disabled || (!hasValidHash && hasImageCensor)
        let alternate = (try? document.select("[data-clickgoal=dc_more]").first()?.attr("data-href"))
            .flatMap { absoluteURL($0, base: pageURL) }

        return VSThemesDetail(
            pageURL: pageURL,
            title: title,
            description: metaDescription.isEmpty ? nil : metaDescription,
            workshopID: workshopID,
            posterURL: poster,
            files: files,
            downloadHash: (hash?.isEmpty == false) ? hash : nil,
            downloadNode: node,
            isNSFW: isNSFW,
            nsfwLocked: nsfwLocked,
            alternateDownloadPageURL: alternate,
            buttonDisabled: disabled,
            hasImageCensor: hasImageCensor,
            pageUserID: pageUserID,
            wallpaperType: wallpaperType,
            resolution: resolution,
            frameRate: frameRate,
            durationSeconds: durationSeconds,
            sizeText: sizeText,
            category: category,
            viewCountText: viewCountText,
            author: author.isEmpty ? nil : author
        )
    }

    // MARK: 移动端竖屏视频壁纸（/en/mobile）

    /// 移动端列表 / 标签 URL（`/en/mobile`、`/en/mobile/new`、`/en/mobile/best`、`/en/mobile/tag/{tag}`）。
    static func mobileListURL(sort: MobileSort = .all, tag: String? = nil) -> URL? {
        if let rawTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTag.isEmpty {
            let clean = rawTag.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            if let encoded = clean.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), !encoded.isEmpty {
                return URL(string: "\(siteOrigin)/en/mobile/tag/\(encoded)")
            }
        }
        return URL(string: "\(siteOrigin)/en/mobile\(sort.pathSuffix)")
    }

    /// 解析移动端列表页（优先 `<script id="verticalGridJSON">`，兜底 `figure.verticalItem` DOM）。
    static func parseMobileList(html: String, baseURL: URL) throws -> [VSThemesMobileItem] {
        guard !isChallengePage(html: html) else { throw ParseError.invalidHTML }
        let document = try SwiftSoup.parse(html, baseURL.absoluteString)

        var items: [VSThemesMobileItem] = []
        var seen = Set<Int>()

        if let jsonText = try? document.select("script#verticalGridJSON").first()?.data(),
           !jsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for entry in parseMobileJSONBatch(jsonText, baseURL: baseURL) where !seen.contains(entry.id) {
                seen.insert(entry.id)
                items.append(entry)
            }
        }

        // DOM 补充/兜底（包括滚动加载后追加到 .verticalGrid 的卡片）
        if let cards = try? document.select("figure.verticalItem") {
            for card in cards {
                guard let link = try? card.select("a.verticalItemBox").first(),
                      let href = try? link.attr("href"),
                      let detailURL = absoluteURL(href, base: baseURL),
                      let id = mobileID(from: detailURL),
                      !seen.contains(id) else { continue }
                seen.insert(id)
                let title = ((try? card.select("figcaption.verticalItemTitle").text()) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let photo = (try? card.select("img").first()?.attr("src")).flatMap { absoluteURL($0, base: baseURL) }
                let adult = (photo?.path.lowercased().contains("nsfw") ?? false)
                    || card.hasClass("filter-adult")
                    || link.hasClass("filter-adult")
                items.append(VSThemesMobileItem(
                    id: id,
                    detailURL: detailURL,
                    title: title.isEmpty ? "Mobile #\(id)" : title,
                    photoURL: photo,
                    videoWebMURL: nil,
                    videoMP4URL: nil,
                    adult: adult
                ))
            }
        }
        return items
    }

    /// 解析移动端滚动翻页或内联 JSON 数组（兼容裸数组或 `{items/data/list:[...]}` 包装）。
    static func parseMobileJSONBatch(_ jsonText: String, baseURL: URL) -> [VSThemesMobileItem] {
        guard let data = jsonText.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let array: [[String: Any]]
        if let direct = raw as? [[String: Any]] {
            array = direct
        } else if let dict = raw as? [String: Any] {
            array = (dict["items"] as? [[String: Any]])
                ?? (dict["data"] as? [[String: Any]])
                ?? (dict["list"] as? [[String: Any]])
                ?? (dict["videos"] as? [[String: Any]])
                ?? []
        } else {
            return []
        }

        var result: [VSThemesMobileItem] = []
        var seen = Set<Int>()
        for obj in array {
            let id: Int
            if let num = obj["id"] as? Int {
                id = num
            } else if let str = obj["id"] as? String, let num = Int(str) {
                id = num
            } else {
                continue
            }
            guard id > 0, !seen.contains(id) else { continue }
            if (obj["draft"] as? Bool) == true
                || (obj["treatment"] as? Bool) == true
                || (obj["moderate"] as? Bool) == true {
                continue
            }
            seen.insert(id)
            let urlStr = (obj["url"] as? String) ?? "\(siteOrigin)/en/mobile/\(id)"
            guard let detailURL = absoluteURL(urlStr, base: baseURL) else { continue }
            let rawTitle = (obj["titleshort"] as? String) ?? (obj["title"] as? String) ?? ""
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let photo = (obj["photo"] as? String).flatMap { absoluteURL($0, base: baseURL) }
            let webm = (obj["video"] as? String).flatMap { absoluteURL($0, base: baseURL) }
            let mp4 = (obj["altvideo"] as? String).flatMap { absoluteURL($0, base: baseURL) }
            let adultInt = (obj["adult"] as? Int) ?? ((obj["adult"] as? Bool) == true ? 1 : 0)
            let adult = adultInt != 0
                || (photo?.path.lowercased().contains("nsfw") ?? false)
                || (mp4?.path.lowercased().contains("nsfw") ?? false)
            result.append(VSThemesMobileItem(
                id: id,
                detailURL: detailURL,
                title: title.isEmpty ? "Mobile #\(id)" : title,
                photoURL: photo,
                videoWebMURL: webm,
                videoMP4URL: mp4,
                adult: adult
            ))
        }
        return result
    }

    /// 解析移动端详情页（`<script id="verticalFullJSON">`）。
    static func parseMobileDetail(html: String, pageURL: URL) throws -> VSThemesMobileDetail {
        guard !isChallengePage(html: html) else { throw ParseError.invalidHTML }
        let document = try SwiftSoup.parse(html, pageURL.absoluteString)
        guard let jsonText = try? document.select("script#verticalFullJSON").first()?.data(),
              let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError.invalidHTML
        }
        let id = (obj["id"] as? Int)
            ?? (obj["id"] as? String).flatMap(Int.init)
            ?? mobileID(from: pageURL)
            ?? 0
        let rawTitle = (obj["titleshort"] as? String) ?? (obj["title"] as? String) ?? ""
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let photo = (obj["photo"] as? String).flatMap { absoluteURL($0, base: pageURL) }
        let webm = (obj["video"] as? String).flatMap { absoluteURL($0, base: pageURL) }
        let mp4 = (obj["altvideo"] as? String).flatMap { absoluteURL($0, base: pageURL) }
        let author = (obj["user"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let viewsCount = (obj["views_count"] as? Int) ?? (obj["views_count"] as? String).flatMap(Int.init)
        let resolution = (obj["resolution"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sizeText = (obj["size"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fps = (obj["fps"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration: Double? = {
            if let d = obj["duration"] as? Double { return d }
            if let i = obj["duration"] as? Int { return Double(i) }
            if let s = obj["duration"] as? String { return Double(s) }
            return nil
        }()
        let adultInt = (obj["adult"] as? Int) ?? ((obj["adult"] as? Bool) == true ? 1 : 0)
        let adult = adultInt != 0
            || (photo?.path.lowercased().contains("nsfw") ?? false)
            || (mp4?.path.lowercased().contains("nsfw") ?? false)

        return VSThemesMobileDetail(
            id: id,
            pageURL: pageURL,
            title: title.isEmpty ? "Mobile #\(id)" : title,
            photoURL: photo,
            videoWebMURL: webm,
            videoMP4URL: mp4,
            author: author?.isEmpty == false ? author : nil,
            viewsCount: viewsCount,
            resolution: resolution?.isEmpty == false ? resolution : nil,
            sizeText: sizeText?.isEmpty == false ? sizeText : nil,
            fps: fps?.isEmpty == false ? fps : nil,
            durationSeconds: duration,
            adult: adult
        )
    }

    static func mobileID(from url: URL) -> Int? {
        guard let raw = firstMatch(in: url.path, pattern: #"/mobile/(\d+)(?:/|$)"#) else { return nil }
        return Int(raw)
    }

    static func isMobileDetailURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              host == "vsthemes.org" || host.hasSuffix(".vsthemes.org") else { return false }
        return mobileID(from: url) != nil
    }

    // MARK: 工具

    /// 搜索冷却提示页识别（站点实测两次 `/en/search` 请求间隔 <2s 会返回冷却提示且 0 结果）。
    static func isSearchCooldownPage(html: String) -> Bool {
        html.contains("Wait at least 2 seconds")
            || html.contains("Подождите не менее")
    }

    /// 站盾质询页识别（title / 表单标记）。
    static func isChallengePage(html: String) -> Bool {
        html.contains("Checking browser")
            || html.contains("Проверка браузера")
            || html.contains("name=\"asap_shield\"")
    }

    /// 站点登录态：DLE 页面全局 `userid`（游客 0 / usergroup 5）。
    /// 站点无账密登录，仅 Yandex/VK OAuth 与 MAX/VK PIN，登录由用户在可见窗自行完成。
    static func parseUserID(html: String) -> Int? {
        guard let value = firstMatch(in: html, pattern: #"userid\s*=\s*(\d+)"#) else { return nil }
        return Int(value)
    }

    static func isLoggedIn(html: String) -> Bool {
        (parseUserID(html: html) ?? 0) != 0
    }

    /// 站点登录用户名：DLE 页面全局 `username = '...'`（用于直达 `/en/user/{username}/#nsfw` 设置）。
    static func parseUsername(html: String) -> String? {
        guard let raw = firstMatch(in: html, pattern: #"username\s*=\s*['"]([^'"]+)['"]"#) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 站点详情 URL 识别（支持 PC `/wallpapers/.../{id}-{slug}.html` 与移动端 `/mobile/{id}`）。
    static func isWallpaperDetailURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              host == "vsthemes.org" || host.hasSuffix(".vsthemes.org") else { return false }
        return (url.path.contains("/wallpapers/") && newsID(from: url) != nil)
            || mobileID(from: url) != nil
    }

    /// 过盾/PoW 重定向偏航判定：
    /// 1) 请求的是子页面，但站点过盾后跳回根首页（`/` 或 `/en/`）；
    /// 2) 请求的是翻页 `/page/{N}/`，但落点丢失了 `/page/{N}`（被踢回第 1 页）。
    static func didRedirectAwayToHome(requested: URL, landed: URL?) -> Bool {
        guard let landed else { return false }
        let reqPath = requested.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let landedPath = landed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let isRequestedSubpage = !reqPath.isEmpty && reqPath != "en" && reqPath != "ru"
        let isLandedHome = landedPath.isEmpty || landedPath == "en" || landedPath == "ru"
        if isRequestedSubpage && isLandedHome { return true }
        if let reqPage = firstMatch(in: reqPath, pattern: #"/page/(\d+)$"#) {
            let landedPage = firstMatch(in: landedPath, pattern: #"/page/(\d+)$"#)
            if landedPage != reqPage { return true }
        }
        return false
    }

    /// PoW 中间壳页（🚀 Loading + shieldChallenge 表单）：页面自身脚本会解出
    /// nonce 并 POST 后 reload；fetcher 必须等它跳走，不能当最终页返回。
    static func isPoWShellPage(html: String) -> Bool {
        html.contains("shieldChallenge=1") || html.contains("🚀 Loading")
    }

    /// do=download 错误页识别（Referer 缺失 / hash 失效 → 15s 跳首页）。
    static func isDownloadErrorPage(html: String) -> Bool {
        html.contains("The referrer is missing")
            || html.contains("referrer is missing")
            || html.contains("Вернитесь на сайт")
            || html.contains("Hash error")
            || html.contains("Invalid hash")
            || html.contains("Неверный хэш")
    }

    /// do=download 返回的 NSFW / 年龄确认 / 需登录拦截页识别。
    /// 仅检查可见正文（自动剔除 `<script>` 内全站共用 `words` 词典，避免误命中）。
    static func isNSFWDownloadBlockedPage(text: String, landedURL: URL? = nil) -> Bool {
        if let path = landedURL?.path.lowercased(),
           path.contains("/login") || path.contains("/auth") {
            return true
        }
        let cleaned: String
        if text.contains("<script") {
            let stripped = text.replacingOccurrences(
                of: #"<script\b[^>]*>[\s\S]*?</script>"#,
                with: " ",
                options: [.regularExpression, .caseInsensitive]
            )
            cleaned = stripped.lowercased()
        } else {
            cleaned = text.lowercased()
        }
        let markers = [
            "confirm your age",
            "confirm that you are already 18",
            "in the profile settings",
            "need to log in",
            "log in to your profile",
            "подтвердите свой возраст",
            "подтвердите, что вам уже исполнилось 18",
            "войдите в свой профиль",
            "необходимо авторизоваться",
            "доступ к материалам 18+",
        ]
        return markers.contains { cleaned.contains($0) }
    }

    /// do=download / dnew 交互式验证码下载页识别。
    static func isDownloadCaptchaPage(html: String) -> Bool {
        let lowered = html.lowercased()
        return lowered.contains("class=\"dnew\"")
            || lowered.contains("cf-turnstile")
            || lowered.contains("g-recaptcha")
            || lowered.contains("connectcaptcha")
    }

    /// 若 do=download 未走 HTTP 302 而是在 HTML 内直接给出签名直链，提取之。
    static func extractSignedZipURL(from html: String) -> URL? {
        let pattern = #"https://[A-Za-z0-9._-]+/(?:[^"'<>\\\s]+)\.zip\?[^"'<>\\\s]*X-Amz-Signature=[^"'<>\\\s]+"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range, in: html) else { return nil }
        let raw = String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
        return URL(string: raw)
    }

    /// 构造与站点 `core.js` `AppDownload.starter` 一致的直连下载中转 URL。
    static func directDownloadURL(
        newsID: String,
        hash: String,
        node: Int,
        userID: Int,
        locale: String = "en"
    ) -> URL? {
        guard !newsID.isEmpty, !hash.isEmpty else { return nil }
        var components = URLComponents(string: siteOrigin + "/index.php")
        components?.queryItems = [
            URLQueryItem(name: "do", value: "download"),
            URLQueryItem(name: "id", value: newsID),
            URLQueryItem(name: "hl", value: locale.isEmpty ? "en" : locale),
            URLQueryItem(name: "hash", value: hash),
            URLQueryItem(name: "node", value: String(max(1, node))),
            URLQueryItem(name: "userid", value: String(max(0, userID))),
        ]
        return components?.url
    }

    static func newsID(from url: URL) -> String? {
        firstMatch(in: url.lastPathComponent, pattern: #"^(\d+)-"#)
    }

    static func absoluteURL(_ raw: String, base: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil { return url }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL
    }

    private static func statistic(in card: Element, title: String) -> String? {
        guard let li = try? card.select("li[title=\(title)]").first() else { return nil }
        return try? li.select("span").text()
    }

    /// 从 `.tSnap` 文件清单与信息表推断 Wallpaper Engine 壁纸类型（`Scene` / `Video` / `Web`）。
    static func inferWallpaperType(
        files: [VSThemesFileEntry],
        durationSeconds: Double? = nil,
        frameRate: String? = nil
    ) -> String? {
        let names = files.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if names.contains(where: { $0.hasSuffix(".pkg") || $0 == "scene.json" }) {
            return "Scene"
        }
        if names.contains(where: { $0.hasSuffix(".html") || $0.hasSuffix(".htm") }) {
            return "Web"
        }
        let videoExts = [".mp4", ".webm", ".mkv", ".mov", ".avi", ".m4v", ".wmv"]
        if names.contains(where: { name in videoExts.contains(where: { name.hasSuffix($0) }) }) {
            return "Video"
        }
        if durationSeconds != nil || frameRate != nil {
            return "Video"
        }
        return nil
    }

    /// 解析信息表时长文案（支持 `"30 sec."`、`"1 min. 20 sec."`、`"01:30"`、`"45 сек."`）。
    static func parseDurationSeconds(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains(":") {
            let parts = trimmed.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 2 {
                let total = parts[0] * 60 + parts[1]
                return total > 0 ? total : nil
            } else if parts.count == 3 {
                let total = parts[0] * 3600 + parts[1] * 60 + parts[2]
                return total > 0 ? total : nil
            }
        }
        var total: Double = 0
        var matched = false
        if let minStr = firstMatch(in: trimmed, pattern: #"(\d+(?:\.\d+)?)\s*(?:min|мин|m\b)"#),
           let mins = Double(minStr) {
            total += mins * 60
            matched = true
        }
        if let secStr = firstMatch(in: trimmed, pattern: #"(\d+(?:\.\d+)?)\s*(?:sec|сек|s\b)"#),
           let secs = Double(secStr) {
            total += secs
            matched = true
        }
        if matched {
            return total > 0 ? total : nil
        }
        let numeric = trimmed.replacingOccurrences(of: #"[^0-9\.]"#, with: "", options: .regularExpression)
        if let raw = Double(numeric), raw > 0 {
            return raw
        }
        return nil
    }

    /// 从详情页多处位置提取 Steam Workshop ID：
    /// 1) `meta[name=description]` / `og:description` 中的 `Steam workshop <id>`；
    /// 2) 安装说明中的压缩包名（兼容纯数字 `2320358361.zip` 与带后缀 `2276738692_belle_delphine_plushie_gun.zip`）；
    /// 3) 安装目录 `projects\myprojects\<id>`（兼容压缩包自定义名如 `snowy sphere.zip` 但目录仍为数字 ID）；
    /// 4) `.tSnap` 顶层目录名（无扩展名且以 6–12 位数字开头）；
    /// 5) 页面内直链 `steamcommunity.com/sharedfiles/filedetails/?id=<id>`。
    static func extractWorkshopID(
        metaDescription: String,
        ogDescription: String = "",
        html: String,
        files: [VSThemesFileEntry] = []
    ) -> String? {
        let metaPattern = #"(?i)Steam\s+workshop\s+(\d{6,12})\b"#
        if let id = firstMatch(in: metaDescription, pattern: metaPattern)
            ?? firstMatch(in: ogDescription, pattern: metaPattern) {
            return id
        }
        if let id = firstMatch(
            in: html,
            pattern: #"(?i)«(?:&nbsp;|\s)*<b>(?:&nbsp;|\s)*(\d{6,12})(?:[_\-\s][^<]*)?\.(?:zip|rar|7z)(?:&nbsp;|\s)*</b>(?:&nbsp;|\s)*»"#
        ) {
            return id
        }
        if let id = firstMatch(
            in: html,
            pattern: #"(?i)myprojects[\\/](\d{6,12})(?:[_\-\s<»"\\/]|$)"#
        ) {
            return id
        }
        for entry in files {
            let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains(".") else { continue }
            if let id = firstMatch(in: trimmed, pattern: #"^(\d{6,12})(?:[_\-\s].*)?$"#) {
                return id
            }
        }
        return firstMatch(
            in: html,
            pattern: #"(?i)steamcommunity\.com/sharedfiles/filedetails/\?id=(\d{6,12})\b"#
        )
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}