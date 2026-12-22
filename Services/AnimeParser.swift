import Foundation
import SwiftSoup

// MARK: - 动漫解析服务

/// 动漫内容解析服务
/// 支持多解析源自动切换：遍历多个规则，成功即返回
actor AnimeParser {
    static let shared = AnimeParser()

    private let htmlParser = HTMLParser.shared
    /// 绕过系统代理的直连会话（共享 Cookie 存储，供国内动漫源优先直连使用；不在 init 读偏好）。
    private let directSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()

    // MARK: - 搜索动漫

    /// 搜索动漫（多源自动切换）
    func search(
        query: String,
        rules: [AnimeRule],
        page: Int = 1
    ) async throws -> [AnimeSearchResult] {
        for rule in rules where !rule.deprecated {
            do {
                let results = try await searchWithRule(query: query, rule: rule, page: page)
                if !results.isEmpty {
                    print("[AnimeParser] Found \(results.count) results using rule: \(rule.name)")
                    return results
                }
            } catch let error as AnimeParserError {
                // captcha、noResult 直接抛出，不尝试其他源
                switch error {
                case .captchaRequired, .noResult:
                    throw error
                default:
                    print("[AnimeParser] Rule \(rule.name) failed: \(error)")
                    continue
                }
            } catch {
                print("[AnimeParser] Rule \(rule.name) failed: \(error)")
                continue
            }
        }
        return []
    }

    // MARK: - 查询 Bangumi 详情页播放列表 (Kazumi querychapterRoads)

    /// 使用规则的 chapterRoads 选择器解析 Bangumi 详情页的播放列表
    /// 参考 Kazumi Plugin.querychapterRoads
    func querychapterRoads(detailURL: String, rule: AnimeRule) async throws -> [AnimeDetail] {
        print("\n[AnimeParser] ========== 查询 Bangumi 详情页 ==========")
        print("[AnimeParser] 规则: \(rule.name) (id: \(rule.id), api: \(rule.api))")

        try AnimeAPIRuleEngine.validateRule(rule)
        if rule.chapterMode == .api, let config = rule.chapterApiConfig {
            let request = try AnimeAPIRuleEngine.prepareRequest(config.request, variables: ["source": .string(detailURL)], rule: rule)
            let data = try await fetchAPIResponse(request, rule: rule)
            let details = try AnimeAPIRuleEngine.parseChapters(data, config: config, source: detailURL, rule: rule)
            guard !details.isEmpty else { throw AnimeParserError.noResult }
            return details
        }

        guard let resolvedURL = URL(string: detailURL, relativeTo: URL(string: rule.baseURL))?.absoluteURL,
              ["http", "https"].contains(resolvedURL.scheme ?? "") else { throw AnimeParserError.invalidURL("detail") }
        let url = resolvedURL.absoluteString

        let html: String
        do {
            html = try await fetchHTML(url: url, rule: rule)
        } catch {
            print("[AnimeParser] 获取详情页失败: \(error)")
            if let parserError = error as? AnimeParserError { throw parserError }
            throw AnimeParserError.networkError(error)
        }

        print("[AnimeParser] HTML 长度: \(html.count) 字符")

        // 检测验证码（优先使用规则配置，如未配置则使用通用检测）
        if let antiCrawler = rule.antiCrawlerConfig, antiCrawler.enabled {
            if detectCaptcha(in: html, config: antiCrawler) {
                print("[AnimeParser] ⚠️ 检测到验证码（规则配置），需要使用 WebView 验证")
                throw AnimeParserError.captchaRequired
            }
        } else if detectCommonCaptcha(in: html) {
            // 即使规则未启用反爬虫，如果检测到明显的验证码标记，也触发验证
            print("[AnimeParser] ⚠️ 检测到验证码（通用检测），需要使用 WebView 验证")
            throw AnimeParserError.captchaRequired
        }

        // chapterRoads + chapterResult 为 XPath 时应用 Kanna 解析（与 api 字段无关，兼容 Kazumi 官方 api "1" 规则）
        if shouldUseXPathChapterRoads(rule), let detailXPath = rule.xpath?.detail {
            return try await parseChapterRoadsWithXPath(html: html, url: url, rule: rule, detailXPath: detailXPath)
        } else {
            return try await parseChapterRoadsWithCSS(html: html, url: url, rule: rule)
        }
    }

    /// 使用 XPath 解析剧集列表 (Kazumi v2 规则)
    private func parseChapterRoadsWithXPath(html: String, url: String, rule: AnimeRule, detailXPath: AnimeDetailXPath) async throws -> [AnimeDetail] {
        let chapterRoads = detailXPath.episodes ?? ""
        let chapterResult = rule.xpath?.list?.list ?? ""

        print("[AnimeParser] 使用 XPath 解析")
        print("[AnimeParser] chapterRoads: \(chapterRoads)")
        print("[AnimeParser] chapterResult: \(chapterResult)")

        let roads = try HTMLXPathParser.parseChapterRoads(
            html: html,
            chapterRoads: chapterRoads,
            chapterResult: chapterResult
        )

        print("[AnimeParser] 找到 \(roads.count) 个播放列表")

        var details: [AnimeDetail] = []
        for (index, road) in roads.enumerated() {
            let episodes = road.episodes.map { ep in
                AnimeDetail.AnimeEpisodeItem(
                    id: ep.url,
                    name: ep.name,
                    episodeNumber: 0, // 将在后面设置
                    url: ep.url,
                    thumbnailURL: nil
                )
            }

            // 处理相对路径并设置剧集编号
            let processedEpisodes = episodes.enumerated().map { (index, ep) -> AnimeDetail.AnimeEpisodeItem in
                let finalURL = URL(string: ep.url, relativeTo: URL(string: rule.baseURL))?.absoluteURL.absoluteString ?? ep.url
                return AnimeDetail.AnimeEpisodeItem(
                    id: finalURL,
                    name: ep.name,
                    episodeNumber: extractEpisodeNumber(from: ep.name, fallback: index + 1),
                    url: finalURL,
                    thumbnailURL: nil
                )
            }

            let detail = AnimeDetail(
                id: url + "#\(index)",
                title: road.roadName,
                coverURL: nil,
                description: nil,
                status: nil,
                rating: nil,
                episodes: processedEpisodes,
                sourceId: rule.id
            )
            details.append(detail)
        }

        print("[AnimeParser] 解析完成: 共 \(details.count) 个播放列表")
        print("[AnimeParser] ========== 查询结束 ==========\n")

        if details.isEmpty {
            throw AnimeParserError.noResult
        }

        return details
    }

    /// 使用 CSS 选择器解析剧集列表 (v1 规则)
    /// 智能处理两种模式：
    /// 1. episodeList 直接指向剧集链接（如 "a[href*='/play/']"）
    /// 2. episodeList 指向播放列表容器（如 ".playlist"），每个容器内有多个剧集
    private func parseChapterRoadsWithCSS(html: String, url: String, rule: AnimeRule) async throws -> [AnimeDetail] {
        let document = try SwiftSoup.parse(html)
        
        guard let episodeListSelector = rule.episodeList, !episodeListSelector.isEmpty else {
            throw AnimeParserError.parseError(LocalizationService.shared.t("缺少 episodeList 选择器"))
        }
        
        // 第一步：获取所有匹配 episodeList 的元素
        let elements = try document.select(episodeListSelector)
        print("[AnimeParser] 使用 CSS 选择器解析，找到 \(elements.count) 个元素")
        
        // 第二步：智能判断选择器类型
        // 如果所有匹配的元素都是 <a> 标签，则直接将其作为剧集列表
        let isDirectEpisodeLinks = elements.array().allSatisfy { element in
            element.tagName().lowercased() == "a"
        }
        
        var details: [AnimeDetail] = []
        
        if isDirectEpisodeLinks {
            // 模式1：episodeList 直接指向剧集链接
            print("[AnimeParser] 检测到直接剧集链接模式")
            
            let episodes: [AnimeDetail.AnimeEpisodeItem] = elements.array().enumerated().compactMap { (index, element) in
                guard let href = try? element.attr("href"), !href.isEmpty else { return nil }
                let name = (try? element.text().trimmingCharacters(in: .whitespacesAndNewlines)) 
                    ?? String(format: LocalizationService.shared.t("第%@集"), String(describing: index + 1))
                
                var finalURL = href
                if !finalURL.hasPrefix("http") {
                    finalURL = rule.baseURL + (finalURL.hasPrefix("/") ? "" : "/") + finalURL
                }
                
                return AnimeDetail.AnimeEpisodeItem(
                    id: finalURL,
                    name: name,
                    episodeNumber: extractEpisodeNumber(from: name, fallback: index + 1),
                    url: finalURL,
                    thumbnailURL: nil
                )
            }
            
            if !episodes.isEmpty {
                details.append(AnimeDetail(
                    id: url,
                    title: LocalizationService.shared.t("播放列表"),
                    coverURL: nil,
                    description: nil,
                    status: nil,
                    rating: nil,
                    episodes: episodes,
                    sourceId: rule.id
                ))
            }
        } else {
            // 模式2：episodeList 指向播放列表容器
            print("[AnimeParser] 检测到播放列表容器模式")
            
            var roadCount = 1
            for element in elements {
                let roadName = (try? element.select(".title, h3, h4, .playlist-title").first()?.text().trimmingCharacters(in: .whitespacesAndNewlines)) 
                    ?? String(format: LocalizationService.shared.t("播放列表%@"), String(describing: roadCount))
                
                // 在容器内查找剧集链接
                // 优先使用 episodeLink 选择器，否则查找所有 <a> 标签
                let episodeElements: Elements
                if let episodeLink = rule.episodeLink, !episodeLink.isEmpty {
                    episodeElements = try element.select(episodeLink)
                } else {
                    episodeElements = try element.select("a")
                }
                
                let episodes: [AnimeDetail.AnimeEpisodeItem] = episodeElements.array().enumerated().compactMap { (index, epElement) in
                    guard let href = try? epElement.attr("href"), !href.isEmpty,
                          let name = try? epElement.text().trimmingCharacters(in: .whitespacesAndNewlines) else {
                        return nil
                    }
                    
                    // 过滤无效链接（导航链接等）
                    let lowerHref = href.lowercased()
                    let invalidPaths = ["/", "/index.html", "/index.php", "#", "javascript:", "javascript:void(0)"]
                    if invalidPaths.contains(lowerHref) || href.hasPrefix("#") {
                        return nil
                    }
                    
                    var finalURL = href
                    if !finalURL.hasPrefix("http") {
                        finalURL = rule.baseURL + (finalURL.hasPrefix("/") ? "" : "/") + finalURL
                    }
                    
                    return AnimeDetail.AnimeEpisodeItem(
                        id: finalURL,
                        name: name,
                        episodeNumber: extractEpisodeNumber(from: name, fallback: index + 1),
                        url: finalURL,
                        thumbnailURL: nil
                    )
                }
                
                if !episodes.isEmpty {
                    details.append(AnimeDetail(
                        id: url + "#\(roadCount)",
                        title: roadName,
                        coverURL: nil,
                        description: nil,
                        status: nil,
                        rating: nil,
                        episodes: episodes,
                        sourceId: rule.id
                    ))
                    roadCount += 1
                }
            }
        }

        if details.isEmpty {
            throw AnimeParserError.noResult
        }

        print("[AnimeParser] 成功解析 \(details.count) 个播放列表")
        for (index, detail) in details.enumerated() {
            print("[AnimeParser]   [\(index + 1)] \(detail.title): \(detail.episodes.count) 集")
        }

        return details
    }

    // MARK: - 使用指定规则搜索 (Kazumi 风格)

    /// 使用指定规则搜索（参考 Kazumi Plugin.queryBangumi）
    /// 支持 XPath (v2) 和 CSS (v1) 两种规则格式
    func searchWithRule(query: String, rule: AnimeRule, page: Int = 1) async throws -> [AnimeSearchResult] {
        print("\n[AnimeParser] ========== 开始搜索 ==========")
        print("[AnimeParser] 规则: \(rule.name) (id: \(rule.id), api: \(rule.api))")
        print("[AnimeParser] 关键词: \(query), 页码: \(page)")

        try AnimeAPIRuleEngine.validateRule(rule)
        if rule.searchMode == .api, let config = rule.searchApiConfig {
            let request = try AnimeAPIRuleEngine.prepareRequest(config.request, variables: ["keyword": .string(query), "page": .number(Double(page))], rule: rule)
            let data = try await fetchAPIResponse(request, rule: rule)
            let results = try AnimeAPIRuleEngine.parseSearch(data, config: config, rule: rule)
            guard !results.isEmpty else { throw AnimeParserError.noResult }
            return results
        }

        var url = rule.searchURL

        // XPath 搜索 URL：许多 Kazumi 规则（如官方 AGE.json）在 JSON 里写 api 为 "1"，但 search 仍为 XPath，需与下方解析分支一致
        if shouldUseXPathSearch(rule), let search = rule.xpath?.search,
           !search.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            url = search.url
        }

        // Kazumi 风格：对关键词进行百分编码
        // 注意：中文需要编码才能作为 URL 参数
        let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        url = url
            .replacingOccurrences(of: "{keyword}", with: encodedQuery)
            .replacingOccurrences(of: "{page}", with: "\(page)")
            .replacingOccurrences(of: "@keyword", with: encodedQuery)


        let html: String
        do {
            html = try await fetchHTML(url: url, rule: rule)
        } catch {
            print("[AnimeParser] 网络请求失败: \(error)")
            if let parserError = error as? AnimeParserError { throw parserError }
            throw AnimeParserError.networkError(error)
        }

        print("[AnimeParser] HTML 长度: \(html.count) 字符")

        // 检测验证码（优先使用规则配置，如未配置则使用通用检测）
        if let antiCrawler = rule.antiCrawlerConfig, antiCrawler.enabled {
            if detectCaptcha(in: html, config: antiCrawler) {
                print("[AnimeParser] ⚠️ 检测到验证码（规则配置），需要使用 WebView 验证")
                throw AnimeParserError.captchaRequired
            }
        } else if detectCommonCaptcha(in: html) {
            // 即使规则未启用反爬虫，如果检测到明显的验证码标记，也触发验证
            print("[AnimeParser] ⚠️ 检测到验证码（通用检测），需要使用 WebView 验证")
            throw AnimeParserError.captchaRequired
        }

        // 根据规则字段选择解析方式（勿仅用 api：Kazumi 存在 api=="1" 且仍为 XPath 的规则）
        let results: [AnimeSearchResult]
        if shouldUseXPathSearch(rule), let search = rule.xpath?.search {
            results = try await parseSearchResultsWithXPath(html: html, rule: rule, search: search, searchQuery: query)
        } else {
            results = try await parseSearchResults(html: html, rule: rule, searchQuery: query)
        }

        print("[AnimeParser] 解析结果: \(results.count) 条")
        for (index, result) in results.prefix(3).enumerated() {
            print("[AnimeParser]   [\(index + 1)] \(result.title)")
        }
        print("[AnimeParser] ========== 搜索结束 ==========\n")

        if results.isEmpty {
            throw AnimeParserError.noResult
        }

        return results
    }

    /// 使用 XPath 解析搜索结果 (v2 规则)
    private func parseSearchResultsWithXPath(html: String, rule: AnimeRule, search: AnimeSearchXPath, searchQuery: String? = nil) async throws -> [AnimeSearchResult] {
        print("[AnimeParser] 使用 XPath 解析搜索")
        print("[AnimeParser] searchList: \(search.list)")
        print("[AnimeParser] searchName: \(search.title)")
        print("[AnimeParser] searchResult: \(search.detail)")

        let items = try HTMLXPathParser.parseSearchResults(
            html: html,
            searchList: search.list,
            searchName: search.title,
            searchResult: search.detail,
            searchQuery: searchQuery
        )

        print("[AnimeParser] XPath 解析到 \(items.count) 个结果")

        return items.map { item in
            let fullURL = item.src.hasPrefix("http") ? item.src : rule.baseURL + item.src
            return AnimeSearchResult(
                id: fullURL,
                title: item.name,
                coverURL: nil,
                detailURL: item.src,
                sourceId: rule.id,
                sourceName: rule.name,
                latestEpisode: nil,
                rating: nil
            )
        }
    }

    /// 检测验证码（参考 Kazumi）
    private func detectCaptcha(in html: String, config: AntiCrawlerConfig) -> Bool {
        HTMLXPathParser.detectCaptcha(html: html, config: config)
    }

    /// 检测常见验证码关键词和标记
    /// 优化：避免误判，要求多个条件同时满足或更强的特征
    private func detectCommonCaptcha(in html: String) -> Bool {
        let lowercased = html.lowercased()
        
        // 强验证码特征（高置信度）- 这些几乎 100% 确定是验证码页面
        let strongCaptchaIndicators = [
            "cf-browser-verification",     // Cloudflare 浏览器验证页面
            "__cf_chl_jschl_tk__",      // Cloudflare JS Challenge Token
            "turnstile/v",               // Cloudflare Turnstile widget（精确匹配）
            "challenge-platform",        // Cloudflare Challenge 平台
        ]
        
        // 检查强特征 - 这些几乎肯定是验证码
        if strongCaptchaIndicators.contains(where: { lowercased.contains($0) }) {
            print("[AnimeParser] 检测到强验证码特征")
            return true
        }
        
        // 检查 403 Forbidden 页面是否包含验证码相关元素
        if lowercased.contains("<title>403 forbidden</title>") ||
           lowercased.contains("<title>access denied</title>") {
            // 如果 403 页面中有验证码相关的 input name
            if lowercased.contains("captcha") || lowercased.contains("verify") {
                print("[AnimeParser] 403页面包含验证码元素")
                return true
            }
        }
        
        // === 以下为需要上下文校验的弱/中特征 ===

        // reCAPTCHA / hCaptcha - 只有在真正嵌入验证组件时才算
        let captchaWidgetPatterns = [
            ("g-recaptcha", "class=\"g-recaptcha\""),
            ("h-captcha", "class=\"h-captcha\""),
            ("grecaptcha-display", "grecaptcha-display"),
            ("hcaptcha-widget", "data-hcaptcha-widget"),
        ]

        for (keyword, contextPattern) in captchaWidgetPatterns {
            guard lowercased.contains(keyword) else { continue }
            if lowercased.contains(contextPattern) {
                print("[AnimeParser] 检测到验证码组件: \(contextPattern)")
                return true
            }
        }

        // data-callback 仅在 reCAPTCHA 表单上下文中
        if lowercased.contains("data-callback") {
            if lowercased.contains("sitekey") || lowercased.contains("g-recaptcha") {
                print("[AnimeParser] 检测到 data-callback + sitekey (reCAPTCHA 表单)")
                return true
            }
        }

        // 中文验证码关键词 - 需要表单/图片上下文
        let chineseCaptchaKeywords = [
            "智能验证",
            "安全验证中",
            "请完成安全验证",
            "请输入验证码",
            "点击完成验证",
            "滑动验证"
        ]

        for keyword in chineseCaptchaKeywords {
            guard lowercased.contains(keyword) else { continue }
            if lowercased.contains("captcha") || lowercased.contains("验证码") ||
               lowercased.contains("<img") || lowercased.contains("<input") ||
               lowercased.contains("<form") {
                print("[AnimeParser] 检测到中文验证码上下文: \(keyword)")
                return true
            }
        }

        // 英文验证码关键词 - 同样需要上下文
        let englishCaptchaKeywords = [
            "i'm not a robot",
            "i am not a robot",
            "not a robot",
            "human verification",
            "please verify"
        ]

        for keyword in englishCaptchaKeywords {
            guard lowercased.contains(keyword) else { continue }
            if lowercased.contains("recaptcha") || lowercased.contains("hcaptcha") ||
               lowercased.contains("captcha-image") || lowercased.contains("captcha-img") {
                print("[AnimeParser] 检测到英文验证码上下文: \(keyword)")
                return true
            }
        }

        return false
    }
    
    /// 从 HTML 中提取验证码图片 URL（使用规则配置的选择器）
    private func extractCaptchaImageURL(from html: String, config: AntiCrawlerConfig, baseURL: String) -> String? {
        guard !config.captchaImage.isEmpty else { return nil }
        
        guard let value = HTMLXPathParser.firstAttribute(html: html, xpath: config.captchaImage, attribute: "src") else { return nil }
        return URL(string: value, relativeTo: URL(string: baseURL))?.absoluteURL.absoluteString
    }

    /// 从 HTML 中提取验证码图片 URL（使用常见选择器）
    private func extractCommonCaptchaImageURL(from html: String, baseURL: String) -> String? {
        let document = try? SwiftSoup.parse(html)
        
        // 常见验证码图片选择器
        let selectors = [
            "img[src*='captcha']",
            "img[src*='verify']",
            "img[id*='captcha']",
            "img[class*='captcha']",
            ".captcha img",
            "#captcha img",
            "img[alt*='验证码']",
            "img[alt*='captcha']"
        ]
        
        for selector in selectors {
            if let imgElement = try? document?.select(selector).first(),
               var imageURL = try? imgElement.attr("src"), !imageURL.isEmpty {
                
                // 转换为绝对 URL
                if imageURL.hasPrefix("//") {
                    imageURL = "https:" + imageURL
                } else if imageURL.hasPrefix("/") {
                    imageURL = baseURL + imageURL
                } else if !imageURL.hasPrefix("http") {
                    imageURL = baseURL + "/" + imageURL
                }
                
                return imageURL
            }
        }
        
        return nil
    }

    // MARK: - 获取详情

    func fetchDetail(
        detailURL: String,
        rule: AnimeRule
    ) async throws -> AnimeDetail {
        print("\n[AnimeParser] ========== 获取详情 ==========")
        print("[AnimeParser] 规则: \(rule.name)")
        
        if rule.chapterMode == .api {
            guard let detail = try await querychapterRoads(detailURL: detailURL, rule: rule).first else { throw AnimeParserError.noResult }
            return detail
        }
        let html = try await fetchHTML(url: detailURL, rule: rule)
        print("[AnimeParser] HTML 长度: \(html.count) 字符")
        
        let detail = try parseDetail(html: html, detailURL: detailURL, rule: rule)
        
        print("[AnimeParser] 详情解析成功:")
        print("  标题: \(detail.title)")
        print("  剧集数: \(detail.episodes.count)")
        print("[AnimeParser] ========== 详情结束 ==========\n")
        
        return detail
    }

    // MARK: - 获取视频链接

    func fetchVideoSources(
        episodeURL: String,
        rule: AnimeRule
    ) async throws -> [VideoSource] {
        print("[AnimeParser] ========== 提取视频源 ==========")
        print("[AnimeParser] 规则: \(rule.name)")
        print("[AnimeParser] videoSelector: \(rule.videoSelector ?? "nil")")

        let html = try await fetchHTML(url: episodeURL, rule: rule)
        print("[AnimeParser] HTML 长度: \(html.count) 字符")

        guard let selector = rule.videoSelector else {
            print("[AnimeParser] 无 videoSelector，尝试通用提取")
            let sources = try extractVideoFromHTML(html: html, baseURL: rule.baseURL)
            print("[AnimeParser] 通用提取找到 \(sources.count) 个源")
            return sources
        }

        let document = try SwiftSoup.parse(html)
        let elements = try document.select(selector)
        print("[AnimeParser] 选择器 '\(selector)' 找到 \(elements.count) 个元素")

        var sources: [VideoSource] = []

        for (index, element) in elements.enumerated() {
            let attrName = rule.videoSourceAttr ?? "src"

            var videoURL = (try? element.attr(attrName)) ?? ""
            if videoURL.isEmpty && attrName != "data-src" {
                videoURL = (try? element.attr("data-src")) ?? ""
            }


            guard !videoURL.isEmpty else { continue }

            if !videoURL.hasPrefix("http") {
                videoURL = HTMLParser.shared.makeAbsoluteURL(videoURL, baseURL: rule.baseURL) ?? videoURL
            }

            if isVideoURL(videoURL) {
                let quality = extractQuality(from: videoURL) ?? "embed"
                sources.append(VideoSource(
                    quality: quality,
                    url: videoURL,
                    type: "embed",
                    label: nil
                ))
            } else {
            }
        }

        print("[AnimeParser] 总共找到 \(sources.count) 个视频源")
        print("[AnimeParser] ========== 提取结束 ==========")

        return sources
    }

    // MARK: - 多源自动切换

    func multiSourceSearch(
        query: String,
        rules: [AnimeRule]
    ) async -> [AnimeSearchResult] {
        var allResults: [AnimeSearchResult] = []

        await withTaskGroup(of: [AnimeSearchResult].self) { group in
            for rule in rules where !rule.deprecated {
                group.addTask {
                    do {
                        return try await self.searchWithRule(query: query, rule: rule)
                    } catch {
                        return []
                    }
                }
            }

            for await results in group {
                allResults.append(contentsOf: results)
            }
        }

        return allResults
    }

    // MARK: - Cookie 管理
    
    /// 获取规则相关的 Cookie（从共享存储）
    private func getCookies(for url: URL, rule: AnimeRule) -> String {
        let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
    
    /// 智能路由请求：按 `AnimeNetworkRouting` 决定优先直连（绕过系统代理）还是系统代理，
    /// 失败/超时/403/5xx 时自动回退到另一条路由，兼顾国内直连与海外回国 VPN。
    private func performRoutedData(for request: URLRequest, rule: AnimeRule) async throws -> (Data, URLResponse) {
        let tryDirectFirst = AnimeNetworkRouting.shouldTryDirectFirst(for: request.url)
        let proxyConfigured = AnimeNetworkRouting.isSystemProxyConfigured()

        func isRetryableStatus(_ code: Int, data: Data) -> Bool {
            if code == 403 {
                // 规则显式配置的验证码页面属于站点挑战，不应盲目重跑代理；但普通 403 常见于出口 IP 限制。
                if let anti = rule.antiCrawlerConfig, anti.enabled {
                    let html = String(data: data, encoding: .utf8) ?? ""
                    if detectCaptcha(in: html, config: anti) { return false }
                }
                return true
            }
            return code == 429 || (500...599).contains(code)
        }

        if tryDirectFirst {
            var directRequest = request
            directRequest.timeoutInterval = min(request.timeoutInterval, 8)
            var directResponsePair: (Data, URLResponse)?
            var directError: Error?
            do {
                let pair = try await directSession.data(for: directRequest)
                if let http = pair.1 as? HTTPURLResponse {
                    if (200...299).contains(http.statusCode) {
                        AnimeNetworkRouting.markHostDirectOK(request.url?.host)
                        return pair
                    }
                    if !isRetryableStatus(http.statusCode, data: pair.0) {
                        return pair
                    }
                }
                directResponsePair = pair
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if (error as NSError).code == NSURLErrorCancelled { throw error }
                directError = error
            }

            // 直连失败或被拒，自动回退系统代理。
            do {
                let fallback = try await URLSession.shared.data(for: request)
                if let http = fallback.1 as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    AnimeNetworkRouting.markHostPrefersProxy(request.url?.host)
                }
                return fallback
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let directResponsePair { return directResponsePair }
                throw directError ?? error
            }
        }

        // 先走系统代理；若用户开启了直连优先（只是该 host 先前偏好代理）且代理失败，允许兜底试直连。
        var proxyResponsePair: (Data, URLResponse)?
        var proxyError: Error?
        do {
            let pair = try await URLSession.shared.data(for: request)
            if let http = pair.1 as? HTTPURLResponse {
                if (200...299).contains(http.statusCode) || !AnimeNetworkRouting.preferDirect || !proxyConfigured || !isRetryableStatus(http.statusCode, data: pair.0) {
                    return pair
                }
            } else {
                return pair
            }
            proxyResponsePair = pair
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if (error as NSError).code == NSURLErrorCancelled || !AnimeNetworkRouting.preferDirect || !proxyConfigured {
                throw error
            }
            proxyError = error
        }

        var directRequest = request
        directRequest.timeoutInterval = min(request.timeoutInterval, 8)
        do {
            let fallback = try await directSession.data(for: directRequest)
            if let http = fallback.1 as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                AnimeNetworkRouting.markHostDirectOK(request.url?.host)
            }
            return fallback
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let proxyResponsePair { return proxyResponsePair }
            throw proxyError ?? error
        }
    }

    /// API requests use the shared cookie jar; recognition only opens the existing manual verification flow.
    private func fetchAPIResponse(_ request: URLRequest, rule: AnimeRule) async throws -> Data {
        let (data, response) = try await performRoutedData(for: request, rule: rule)
        let text = String(data: data, encoding: .utf8) ?? ""
        if (rule.antiCrawlerConfig.map { $0.enabled && detectCaptcha(in: text, config: $0) } ?? false) || detectCommonCaptcha(in: text) {
            throw AnimeParserError.captchaRequired
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw AnimeParserError.networkError(URLError(.badServerResponse))
        }
        return data
    }

    // MARK: - HTML 获取

    private func fetchHTML(url: String, rule: AnimeRule) async throws -> String {
        guard let requestURL = URL(string: url) else {
            throw AnimeParserError.invalidURL(url)
        }

        var request = URLRequest(url: requestURL)
        request.timeoutInterval = TimeInterval(rule.timeout ?? 30)
        // ⚠️ 禁用缓存，每次重新请求
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        // 设置 headers
        if let headers = rule.headers {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        // 设置 User-Agent
        if let userAgent = rule.userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        // 设置 Referer（优先使用规则中的 referer，否则使用 baseURL）
        if request.value(forHTTPHeaderField: "Referer") == nil {
            let refererValue = rule.referer?.isEmpty == false ? rule.referer : rule.baseURL
            request.setValue(refererValue, forHTTPHeaderField: "Referer")
        }
        
        // 设置 Cookie（从共享存储自动同步）
        let cookieString = getCookies(for: requestURL, rule: rule)
        if !cookieString.isEmpty {
            request.setValue(cookieString, forHTTPHeaderField: "Cookie")
        }


        let (data, response) = try await performRoutedData(for: request, rule: rule)

        // 检查 HTTP 状态码
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AnimeParserError.networkError(NSError(domain: "AnimeParser", code: -1, userInfo: [NSLocalizedDescriptionKey: t("无效的响应")]))
        }

        print("[AnimeParser] HTTP 状态码: \(httpResponse.statusCode)")

        // 检查状态码
        let antiCrawlerEnabled = rule.antiCrawlerConfig?.enabled ?? false
        switch httpResponse.statusCode {
        case 200...299:
            break // 成功
        case 403:
            // 仅在规则启用反爬虫配置时检测验证码（对齐 Kazumi）
            if antiCrawlerEnabled {
                let html = String(data: data, encoding: .utf8) ?? ""
                if detectCaptcha(in: html, config: rule.antiCrawlerConfig!) {
                    print("[AnimeParser] ⚠️ 403 响应中检测到验证码，需要使用 WebView 验证")
                    throw AnimeParserError.captchaRequired
                }
            }
            throw AnimeParserError.networkError(NSError(domain: "AnimeParser", code: 403, userInfo: [NSLocalizedDescriptionKey: t("访问被拒绝 (403)")]))
        case 404:
            throw AnimeParserError.networkError(NSError(domain: "AnimeParser", code: 404, userInfo: [NSLocalizedDescriptionKey: t("页面不存在 (404)")]))
        case 500...599:
            throw AnimeParserError.networkError(NSError(domain: "AnimeParser", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: String(format: t("服务器错误 (%@)"), String(describing: httpResponse.statusCode))]))
        default:
            throw AnimeParserError.networkError(NSError(domain: "AnimeParser", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: String(format: t("HTTP 错误 (%@)"), String(describing: httpResponse.statusCode))]))
        }

        let html = String(data: data, encoding: .utf8) ?? ""
        print("[AnimeParser] 获取 HTML 成功: \(html.count) 字符")

        if (rule.antiCrawlerConfig.map { $0.enabled && detectCaptcha(in: html, config: $0) } ?? false) || detectCommonCaptcha(in: html) {
            throw AnimeParserError.captchaRequired
        }

        return html
    }

    // MARK: - 搜索结果解析

    private func parseSearchResults(html: String, rule: AnimeRule, searchQuery: String? = nil) async throws -> [AnimeSearchResult] {
        if shouldUseXPathSearch(rule), let search = rule.xpath?.search {
            print("[AnimeParser] 使用 XPath 解析搜索")
            return try await parseSearchResultsWithXPath(html: html, rule: rule, search: search, searchQuery: searchQuery)
        }

        print("[AnimeParser] 使用 CSS 选择器解析 (v1)")
        return try parseSearchResultsV1(html: html, rule: rule, searchQuery: searchQuery)
    }

    /// API v1: 简化 CSS Selector 解析
    private func parseSearchResultsV1(html: String, rule: AnimeRule, searchQuery: String? = nil) throws -> [AnimeSearchResult] {
        let document = try SwiftSoup.parse(html)
        let listSelector = rule.searchList ?? "a"
        print("[AnimeParser] V1 解析 - 列表选择器: \(listSelector)")

        let elements = try document.select(listSelector)
        print("[AnimeParser] 找到 \(elements.count) 个元素")

        var results: [AnimeSearchResult] = []

        // 无效标题列表（导航、页脚等常见非内容链接）
        let invalidTitles = ["首页", "主页", "home", "上一页", "下一页", "尾页", "关于我们", "联系我们", "帮助", "登录", "注册"]
        // 无效 URL 路径
        _ = ["/", "/index.html", "/index.php", "#", ""]

        for element in elements {
            // 提取标题
            var title: String? = nil
            if let nameSelector = rule.searchName, !nameSelector.isEmpty {
                title = try? element.select(nameSelector).first()?.text()
            }
            if title == nil {
                title = try? element.text()
            }
            let finalTitle = (title ?? "Untitled").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)

            // 跳过无效标题
            let lowerTitle = finalTitle.lowercased()
            if invalidTitles.contains(where: { lowerTitle == $0.lowercased() || lowerTitle.hasPrefix($0.lowercased()) }) {
                print("[AnimeParser] ⚠️ 跳过导航项: \(finalTitle)")
                continue
            }

            // 注意：与 Kazumi 保持一致，不做关键词匹配过滤
            // Kazumi 的搜索逻辑仅依赖 XPath，不做标题-关键词启发式过滤

            // 提取封面
            var cover: String? = nil
            if let coverSelector = rule.searchCover, !coverSelector.isEmpty {
                cover = extractAttr(element: element, selector: coverSelector, attr: "src")
                    ?? extractAttr(element: element, selector: coverSelector, attr: "data-src")
            }
            if cover == nil {
                // 默认从 img 标签提取
                cover = try? element.select("img").first()?.attr("src")
                    ?? element.select("img").first()?.attr("data-src")
            }

            // 提取详情链接
            var detail: String? = nil
            if let detailSelector = rule.searchDetail, !detailSelector.isEmpty {
                detail = extractAttr(element: element, selector: detailSelector, attr: "href")
            }
            if detail == nil {
                // 默认从 a 标签提取
                detail = try? element.select("a").first()?.attr("href")
            }

            guard let detailURL = detail, !detailURL.isEmpty else {
                print("[AnimeParser] ⚠️ 跳过元素: 无详情链接")
                continue
            }

            // 过滤无效链接
            let invalidPrefixes = ["javascript:", "mailto:", "tel:", "data:"]
            if invalidPrefixes.contains(where: { detailURL.lowercased().hasPrefix($0) }) {
                continue
            }

            // 跳过指向首页的链接（只匹配完整的无效路径）
            let lowerDetailURL = detailURL.lowercased()
            if lowerDetailURL == "/" || lowerDetailURL == "/index.html" || lowerDetailURL == "/index.php" {
                continue
            }

            // 跳过纯锚点链接
            if detailURL.hasPrefix("#") {
                continue
            }

            let fullDetailURL = HTMLParser.shared.makeAbsoluteURL(detailURL, baseURL: rule.baseURL) ?? detailURL
            let fullCoverURL = HTMLParser.shared.makeAbsoluteURL(cover, baseURL: rule.baseURL)

            // 生成唯一 ID：使用 URL + 标题组合（避免相同 URL 但不同标题的情况）
            let uniqueId = fullDetailURL + "|" + finalTitle

            // 检查是否已存在（去重）
            if results.contains(where: { $0.id == uniqueId }) {
                print("[AnimeParser] ⚠️ 跳过重复结果: \(finalTitle)")
                continue
            }

            print("[AnimeParser] ✓ 解析成功: \(finalTitle)")

            results.append(AnimeSearchResult(
                id: uniqueId,
                title: finalTitle,
                coverURL: fullCoverURL,
                detailURL: fullDetailURL,
                sourceId: rule.id,
                sourceName: rule.name,
                latestEpisode: nil,
                rating: nil
            ))
        }

        return results
    }

    // MARK: - 详情解析

    private func parseDetail(html: String, detailURL: String, rule: AnimeRule) throws -> AnimeDetail {
        let document = try SwiftSoup.parse(html)

        if shouldUseXPathDetailParsing(rule) {
            return try parseDetailV2(html: html, detailURL: detailURL, rule: rule, document: document)
        }
        return try parseDetailV1(html: html, detailURL: detailURL, rule: rule, document: document)
    }
    
    /// API v1: 简化 CSS Selector 解析
    private func parseDetailV1(html: String, detailURL: String, rule: AnimeRule, document: Document) throws -> AnimeDetail {
        // 提取标题
        var title: String? = nil
        if let titleSelector = rule.detailTitle, !titleSelector.isEmpty {
            title = try? document.select(titleSelector).first()?.text()
        }
        let finalTitle = title ?? "Unknown"
        
        // 提取封面
        var cover: String? = nil
        if let coverSelector = rule.detailCover, !coverSelector.isEmpty {
            cover = extractAttr(element: document, selector: coverSelector, attr: "src")
                ?? extractAttr(element: document, selector: coverSelector, attr: "data-src")
        }
        
        // 提取描述、状态、评分
        let description = rule.detailDesc.flatMap { try? document.select($0).first()?.text() }
        let status = rule.detailStatus.flatMap { try? document.select($0).first()?.text() }
        let rating = rule.detailRating.flatMap { try? document.select($0).first()?.text() }

        // 解析剧集列表
        var episodes: [AnimeDetail.AnimeEpisodeItem] = []
        if let listSelector = rule.episodeList, !listSelector.isEmpty {
            let episodeElements = try document.select(listSelector)
            for (index, element) in episodeElements.array().enumerated() {
                // 提取剧集链接
                var episodeLink: String? = nil
                if let linkSelector = rule.episodeLink, !linkSelector.isEmpty {
                    episodeLink = extractAttr(element: element, selector: linkSelector, attr: "href")
                }
                if episodeLink == nil {
                    // 默认从 a 标签提取
                    episodeLink = try? element.select("a").first()?.attr("href")
                }
                
                guard let link = episodeLink, !link.isEmpty else { continue }

                // 提取剧集名称
                var name: String? = nil
                if let nameSelector = rule.episodeName, !nameSelector.isEmpty {
                    name = try? element.select(nameSelector).first()?.text()
                }
                if name == nil {
                    name = try? element.text()
                }
                
                // 提取剧集缩略图
                var thumb: String? = nil
                if let thumbSelector = rule.episodeThumb, !thumbSelector.isEmpty {
                    thumb = extractAttr(element: element, selector: thumbSelector, attr: "src")
                        ?? extractAttr(element: element, selector: thumbSelector, attr: "data-src")
                }

                let fullLink = HTMLParser.shared.makeAbsoluteURL(link, baseURL: rule.baseURL) ?? link
                let fullThumb = HTMLParser.shared.makeAbsoluteURL(thumb, baseURL: rule.baseURL)

                episodes.append(AnimeDetail.AnimeEpisodeItem(
                    id: fullLink,
                    name: name?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines),
                    episodeNumber: extractEpisodeNumber(from: name, fallback: index + 1),
                    url: fullLink,
                    thumbnailURL: fullThumb
                ))
            }
        }

        let fullCoverURL = HTMLParser.shared.makeAbsoluteURL(cover, baseURL: rule.baseURL)

        return AnimeDetail(
            id: detailURL,
            title: finalTitle,
            coverURL: fullCoverURL,
            description: description,
            status: status,
            rating: rating,
            episodes: episodes,
            sourceId: rule.id
        )
    }
    
    /// API v2: XPath 解析 (兼容 Kazumi)
    private func parseDetailV2(html: String, detailURL: String, rule: AnimeRule, document: Document) throws -> AnimeDetail {
        guard let xpath = rule.xpath, let detailXPath = xpath.detail else {
            throw AnimeParserError.parseError("Missing xpath.detail configuration")
        }
        
        // 提取标题
        let title = detailXPath.title.flatMap { selector in
            try? document.select(selector).first()?.text()
        } ?? "Unknown"
        
        // 提取封面
        let cover = detailXPath.cover.flatMap { selector in
            extractAttr(element: document, selector: selector, attr: "src")
                ?? extractAttr(element: document, selector: selector, attr: "data-src")
        }
        
        // 提取描述
        let description = detailXPath.description.flatMap { selector in
            try? document.select(selector).first()?.text()
        }
        
        // 解析剧集列表
        var episodes: [AnimeDetail.AnimeEpisodeItem] = []
        if let episodesSelector = detailXPath.episodes {
            let cssSelector = HTMLParser.shared.convertXPathToCSS(episodesSelector) ?? episodesSelector
            let episodeElements = try document.select(cssSelector)
            
            for (index, element) in episodeElements.array().enumerated() {
                // 提取剧集链接
                let link = detailXPath.episodeLink.flatMap { linkPattern in
                    extractAttr(element: element, selector: linkPattern, attr: "href")
                }
                
                guard let episodeLink = link, !episodeLink.isEmpty else { continue }
                
                // 提取剧集名称
                let name = detailXPath.episodeName.flatMap { namePattern in
                    try? element.select(namePattern).first()?.text()
                }
                
                // 提取剧集缩略图
                let thumb = detailXPath.episodeThumb.flatMap { thumbPattern in
                    extractAttr(element: element, selector: thumbPattern, attr: "src")
                        ?? extractAttr(element: element, selector: thumbPattern, attr: "data-src")
                }
                
                let fullLink = HTMLParser.shared.makeAbsoluteURL(episodeLink, baseURL: rule.baseURL) ?? episodeLink
                let fullThumb = HTMLParser.shared.makeAbsoluteURL(thumb, baseURL: rule.baseURL)
                
                episodes.append(AnimeDetail.AnimeEpisodeItem(
                    id: fullLink,
                    name: name?.trimmingCharacters(in: .whitespacesAndNewlines),
                    episodeNumber: extractEpisodeNumber(from: name, fallback: index + 1),
                    url: fullLink,
                    thumbnailURL: fullThumb
                ))
            }
        }
        
        let fullCoverURL = HTMLParser.shared.makeAbsoluteURL(cover, baseURL: rule.baseURL)
        
        return AnimeDetail(
            id: detailURL,
            title: title,
            coverURL: fullCoverURL,
            description: description,
            status: nil,
            rating: nil,
            episodes: episodes,
            sourceId: rule.id
        )
    }

    // MARK: - XPath / CSS 分支判定（Kazumi 兼容）

    /// 搜索页是否使用 Kanna XPath（`xpath.search` 齐全时优先，不依赖 `api != "1"`）
    private func shouldUseXPathSearch(_ rule: AnimeRule) -> Bool {
        guard rule.searchMode == .xpath, let search = rule.xpath?.search else { return false }
        let list = search.list.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = search.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = search.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return !list.isEmpty && !title.isEmpty && !detail.isEmpty
    }

    /// 详情页剧集列表是否使用 `parseChapterRoadsWithXPath`（需 chapterRoads + chapterResult）
    private func shouldUseXPathChapterRoads(_ rule: AnimeRule) -> Bool {
        guard rule.chapterMode == .xpath, let detail = rule.xpath?.detail,
              let episodesRaw = detail.episodes,
              !episodesRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let listBlock = rule.xpath?.list else {
            return false
        }
        let chapterResult = listBlock.list.trimmingCharacters(in: .whitespacesAndNewlines)
        return !chapterResult.isEmpty
    }

    /// `fetchDetail` 的详情解析：api 为 "2" 或存在可用的 `xpath.detail`（含 Kazumi api "1" + xpath）
    private func shouldUseXPathDetailParsing(_ rule: AnimeRule) -> Bool {
        guard rule.chapterMode == .xpath, let detail = rule.xpath?.detail else { return false }
        let hasEpisodes = detail.episodes.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let hasTitle = detail.title.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let hasCover = detail.cover.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let hasDesc = detail.description.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        return hasEpisodes || hasTitle || hasCover || hasDesc
    }

    // MARK: - 通用视频提取

    private func extractVideoFromHTML(html: String, baseURL: String) throws -> [VideoSource] {
        let document = try SwiftSoup.parse(html)
        var sources: [VideoSource] = []

        // 提取 video 标签
        let videos = try document.select("video")
        for video in videos {
            let src = (try? video.attr("src")) ?? (try? video.attr("data-src")) ?? ""
            if isVideoURL(src) {
                let fullURL = HTMLParser.shared.makeAbsoluteURL(src, baseURL: baseURL) ?? src
                sources.append(VideoSource(
                    quality: "auto",
                    url: fullURL,
                    type: "video",
                    label: nil
                ))
            }

            let videoSources = try video.select("source")
            for vs in videoSources {
                let src = (try? vs.attr("src")) ?? ""
                if isVideoURL(src) {
                    let fullURL = HTMLParser.shared.makeAbsoluteURL(src, baseURL: baseURL) ?? src
                    let quality = (try? vs.attr("label")) ?? (try? vs.attr("data-quality")) ?? "auto"
                    sources.append(VideoSource(
                        quality: quality,
                        url: fullURL,
                        type: "source",
                        label: try? vs.attr("label")
                    ))
                }
            }
        }

        // 提取 iframe (嵌入播放器)
        let iframes = try document.select("iframe")
        for iframe in iframes {
            let src = (try? iframe.attr("src")) ?? (try? iframe.attr("data-src")) ?? ""
            if isEmbedURL(src) {
                let fullURL = HTMLParser.shared.makeAbsoluteURL(src, baseURL: baseURL) ?? src
                sources.append(VideoSource(
                    quality: "embed",
                    url: fullURL,
                    type: "embed",
                    label: nil
                ))
            }
        }

        return sources
    }

    // MARK: - 辅助方法

    private func extractAttr(element: SwiftSoup.Element, selector: String, attr: String) -> String? {
        guard let el = try? element.select(selector).first() else { return nil }
        let val = (try? el.attr(attr)) ?? ""
        return val.isEmpty ? nil : val
    }

    private func extractAttr(element: SwiftSoup.Document, selector: String, attr: String) -> String? {
        guard let el = try? element.select(selector).first() else { return nil }
        let val = (try? el.attr(attr)) ?? ""
        return val.isEmpty ? nil : val
    }

    private func isVideoURL(_ url: String) -> Bool {
        let lowercased = url.lowercased()
        let videoExtensions = ["mp4", "m3u8", "webm", "mkv", "avi", "mov", "mpegurl"]
        if videoExtensions.contains(where: { lowercased.contains($0) }) { return true }
        // 无扩展名的 HLS 常见 query
        if lowercased.contains("format=m3u8") || lowercased.contains("type=m3u8")
            || lowercased.contains("=.m3u8") || lowercased.contains("/hls/") {
            return true
        }
        return false
    }

    private func isEmbedURL(_ url: String) -> Bool {
        let embedHosts = ["player", "embed", "stream", "video", "watch"]
        let lowercased = url.lowercased()
        return embedHosts.contains { lowercased.contains($0) } && url.contains("://")
    }

    private func extractEpisodeNumber(from name: String?, fallback: Int) -> Int {
        guard let name = name, !name.isEmpty else { return fallback }
        
        let patterns = [
            #"第\s*(\d+)\s*[集話话]"#,
            #"EP\s*(\d+)"#,
            #"\b(\d+)\s*[集話话]"#,
            #"SP\s*(\d+)"#,
            #"OVA\s*(\d+)"#,
            #"剧场版\s*(\d+)"#,
            #"^\s*(\d+)\s*$"#,
            #"第\s*(\d+)\s*季"#,
            #"\b(\d+)\s*\.\s*"#,
            #"[^\d](\d+)[^\d]*$"#
        ]
        
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
               let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
               let range = Range(match.range(at: 1), in: name),
               let number = Int(name[range]) {
                return number
            }
        }
        
        return fallback
    }

    private func extractQuality(from url: String) -> String? {
        let patterns = ["(\\d{3,4})p", "(\\d{3,4})_", "quality=(\\w+)", "(\\d{3,4})\\."]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
               let match = regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)),
               let range = Range(match.range(at: 1), in: url) {
                return String(url[range])
            }
        }
        return nil
    }
}

// MARK: - 解析错误

enum AnimeParserError: Error, LocalizedError {
    case invalidURL(String)
    case parseError(String)
    case noRulesAvailable
    case networkError(Error)
    case captchaRequired  // 需要验证码验证（统一使用 WebView 方案）
    case noResult

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "Invalid URL: \(url)"
        case .parseError(let msg):
            return "Parse error: \(msg)"
        case .noRulesAvailable:
            return "No anime rules available"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .captchaRequired:
            return "Captcha verification required"
        case .noResult:
            return "No search results found"
        }
    }
    
    /// 检查是否需要验证码
    var isCaptchaRequired: Bool {
        switch self {
        case .captchaRequired:
            return true
        default:
            return false
        }
    }
}
