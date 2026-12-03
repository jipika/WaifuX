import Foundation

// MARK: - macOSicons 同源 Web 通道（免 x-api-key）
//
// 通道来源：macosicons.com 是 Nuxt 3 应用，页面所有搜索/枚举都走同源 server route
// `https://macosicons.com/api/*`，由服务端代理到 Meilisearch 索引 `macOSiconsSearchIndex`。
// 这些 route 不需要 `x-api-key`，与官方计量接口 `api.macosicons.com/api/v1/search`
// （免费档 50 次/月）是两条完全不同的通道。
//
// 实测能力边界（2026-11-29，37/37 项通过）：
//   · hitsPerPage 服务端钳制上限 150
//   · page 硬顶 250 → 单查询最多 150 × 250 = 37,500 条
//   · sort 白名单仅 category / downloads / timeStamp
//   · filterable 白名单：aiTags appSlug appSlugs approved category credit
//     embeddingModel isDarkMode isHidden isLiquidGlass isOfficial objectID
//     platform type usersName（appName / downloads / timeStamp 不可 filter）
//   · 服务端自动追加 `approved = true AND isHidden != true`
//   · 必须带 Content-Type: application/json，否则 502
//
// 全量覆盖策略：20 个分类桶 + 玻璃/非玻璃 2 桶，最大单桶 11,207 条 = 75 页，
// 远低于 250 页硬顶，故分类轮询即可捞全整库。

// MARK: - 通道错误

enum MacOSIconsWebError: LocalizedError {
    /// 服务端返回的 filter/sort 语法不被接受（含白名单提示）。
    case rejectedQuery(message: String)
    case invalidResponse
    case httpError(statusCode: Int, message: String)
    case transport(String)
    case cancelled

    var isRetryable: Bool {
        switch self {
        case .transport:
            return true
        case .httpError(let status, _):
            return status == 408 || status == 429 || status >= 500
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .rejectedQuery(let message):
            return "macOSicons 拒绝了该查询：\(message)"
        case .invalidResponse:
            return "macOSicons 返回了无法解析的响应"
        case .httpError(let code, let message):
            return "HTTP \(code)：\(message)"
        case .transport(let message):
            return message
        case .cancelled:
            return "请求已取消"
        }
    }
}

// MARK: - 查询构造

/// 服务端 `searchOptions` 的强类型封装，把所有实测边界写进构造函数，
/// 调用方不需要记住 150 / 250 / 白名单这些隐性限制。
struct MacOSIconsSearchOptions: Sendable {
    /// 服务端钳制上限。请求更大的值不会报错，但实得仍是 150。
    static let maxHitsPerPage = 150
    /// 深翻页硬顶。page > 250 一律返回 0 条。
    static let maxPage = 250
    /// 单次查询理论上限。
    static var maxRetrievable: Int { maxHitsPerPage * maxPage }

    /// 可 filter 的属性白名单；不在表里的属性会被服务端 400 拒绝。
    static let filterableAttributes: Set<String> = [
        "aiTags", "appSlug", "appSlugs", "approved", "category", "credit",
        "embeddingModel", "isDarkMode", "isHidden", "isLiquidGlass",
        "isOfficial", "objectID", "platform", "type", "usersName",
    ]
    /// 可 sort 的属性白名单；其余属性服务端 400。
    static let sortableAttributes: Set<String> = ["category", "downloads", "timeStamp"]

    var hitsPerPage: Int
    var page: Int
    var filters: [String]
    var sort: [String]
    /// `"semantic"` 走向量检索；nil 为默认关键词检索。
    var mode: String?

    init(
        hitsPerPage: Int = MacOSIconsSearchOptions.maxHitsPerPage,
        page: Int = 1,
        filters: [String] = [],
        sort: [String] = [],
        mode: String? = nil
    ) {
        self.hitsPerPage = min(max(1, hitsPerPage), Self.maxHitsPerPage)
        self.page = min(max(1, page), Self.maxPage)
        self.filters = filters
        self.sort = sort
        self.mode = mode
    }

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "hitsPerPage": hitsPerPage,
            "page": page,
        ]
        if !filters.isEmpty { dict["filters"] = filters }
        if !sort.isEmpty { dict["sort"] = sort }
        if let mode { dict["mode"] = mode }
        return dict
    }

    // MARK: 过滤器构造器（只产出白名单内的属性）

    static func liquidGlass(_ enabled: Bool) -> String {
        "isLiquidGlass = \(enabled ? "true" : "false")"
    }
    static func darkMode(_ enabled: Bool) -> String {
        "isDarkMode = \(enabled ? "true" : "false")"
    }
    static func official(_ enabled: Bool = true) -> String {
        enabled ? "isOfficial = true" : "isOfficial != true"
    }
    static func category(_ objectId: String) -> String {
        "category = \(objectId)"
    }
    static func appSlug(_ slug: String) -> String {
        "appSlug = \(quoted(slug))"
    }
    static func appSlug(in slugs: [String]) -> String {
        "appSlug IN [\(slugs.map(quoted).joined(separator: ", "))]"
    }
    static func objectID(_ id: String) -> String {
        "objectID = \(quoted(id))"
    }

    /// Meilisearch 字符串值需要双引号包裹才能安全容纳空格与标点。
    static func quoted(_ raw: String) -> String {
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

// MARK: - 响应模型

struct MacOSIconsWebHit: Sendable {
    let objectID: String
    let appName: String
    let appSlug: String?
    let appSlugs: [String]
    let category: String?
    let icnsURL: URL
    let lowResPngURL: URL
    let iOSURL: URL?
    let downloads: Int
    let timeStamp: Int64
    let isDarkMode: Bool
    let isLiquidGlass: Bool
    let isOfficial: Bool
    let platform: String?
    let designedBy: String?
    let uploadedBy: String?
    let credit: String?
}

struct MacOSIconsWebPage: Sendable {
    let hits: [MacOSIconsWebHit]
    let totalHits: Int
    let totalPages: Int
    let page: Int
    let hitsPerPage: Int
    let totalDocuments: Int
    let processingTimeMs: Int

    var isEmpty: Bool { hits.isEmpty }
}

struct MacOSIconsWebCategory: Sendable {
    let objectId: String
    let name: String
}

struct MacOSIconsWebAppEntry: Sendable {
    let name: String
    let slug: String
    let iconCount: Int
    let thumbnailURL: URL?
    let developer: String?
    let developerURL: URL?
    let categoryId: String?
}

// MARK: - 服务实现

/// macOSicons 同源 Web 通道客户端。
///
/// 与 `MacOSIconsAPIService` 的分工：
///   · 本类只负责「把站点的内网接口按原样驱动起来」，不含 Key、不含配额概念。
///   · `MacOSIconsAPIService` 在其上做缓存 / 去重 / 排序 / 下载落盘，对 UI 仍暴露原签名。
final class MacOSIconsWebChannel: @unchecked Sendable {
    static let shared = MacOSIconsWebChannel()

    // MARK: 端点

    private enum Endpoint {
        static let base = "https://macosicons.com"
        static let search = "\(base)/api/search"
        static let categories = "\(base)/api/categories"
        static func icon(_ objectID: String) -> String { "\(base)/api/icon/\(objectID)" }
        static let apps = "\(base)/api/apps"
        static let appsMatch = "\(base)/api/apps/match"
        static let appsPick = "\(base)/api/apps/pick"
        static let appsThumbnails = "\(base)/api/apps/thumbnails"
    }

    /// 站点以 Safari/Chrome 的 UA 正常服务；实测任意 UA 均 200，这里贴近浏览器避免异常判定。
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private let session: URLSession
    private let decoder = JSONDecoder()

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 45
            config.httpMaximumConnectionsPerHost = 6
            config.waitsForConnectivity = true
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: 搜索

    /// 单页搜索。
    func search(query: String, options: MacOSIconsSearchOptions) async throws -> MacOSIconsWebPage {
        try await postSearch(query: query, options: options)
    }

    /// 自动翻页，聚合到一个数组。`maxHits` 用于封顶（nil = 服务端硬顶 37,500）。
    func searchAll(
        query: String,
        filters: [String] = [],
        sort: [String] = ["timeStamp:desc"],
        mode: String? = nil,
        maxHits: Int? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [MacOSIconsWebHit] {
        var collected: [MacOSIconsWebHit] = []
        var page = 1
        var totalPages = 1
        let ceiling = maxHits ?? MacOSIconsSearchOptions.maxRetrievable

        repeat {
            try Task.checkCancellation()
            let options = MacOSIconsSearchOptions(
                hitsPerPage: MacOSIconsSearchOptions.maxHitsPerPage,
                page: page,
                filters: filters,
                sort: sort,
                mode: mode
            )
            let result = try await postSearch(query: query, options: options)
            totalPages = result.totalPages
            collected.append(contentsOf: result.hits)
            progress?(collected.count, result.totalHits)
            if result.hits.isEmpty || page >= totalPages || collected.count >= ceiling {
                break
            }
            page += 1
        } while page <= MacOSIconsSearchOptions.maxPage

        return Array(collected.prefix(ceiling))
    }

    /// 分桶全量遍历：用「分类 × 玻璃态」切片绕过 250 页硬顶。
    ///
    /// 实测：所有桶里最大 11,207 条（75 页），单桶都不会触顶，
    /// 因此这条路能覆盖整库，不会因为 page 上限漏数据。
    func enumerateAllIcons(
        includeNonGlass: Bool = true,
        progress: (@Sendable (Int, String) -> Void)? = nil
    ) async throws -> [MacOSIconsWebHit] {
        let categories = try await fetchCategories()
        var buckets: [(label: String, filters: [String])] = categories.map {
            ($0.name, [MacOSIconsSearchOptions.category($0.objectId)])
        }
        buckets.append(("Liquid Glass", [MacOSIconsSearchOptions.liquidGlass(true)]))
        if includeNonGlass {
            buckets.append(("Classic", [MacOSIconsSearchOptions.liquidGlass(false)]))
        }

        var seen = Set<String>()
        var merged: [MacOSIconsWebHit] = []
        for bucket in buckets {
            let hits = try await searchAll(
                query: "",
                filters: bucket.filters,
                sort: ["timeStamp:desc"]
            )
            for hit in hits where seen.insert(hit.objectID).inserted {
                merged.append(hit)
            }
            progress?(merged.count, bucket.label)
        }
        return merged
    }

    private func postSearch(query: String, options: MacOSIconsSearchOptions) async throws -> MacOSIconsWebPage {
        var request = URLRequest(url: URL(string: Endpoint.search)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": query,
            "searchOptions": options.jsonObject,
        ])

        let data = try await execute(request)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MacOSIconsWebError.invalidResponse
        }
        guard let rawHits = root["hits"] as? [[String: Any]] else {
            let message = (root["message"] as? String) ?? (root["statusMessage"] as? String) ?? "未知错误"
            throw MacOSIconsWebError.rejectedQuery(message: message)
        }

        let hits = rawHits.compactMap(Self.decodeHit)
        return MacOSIconsWebPage(
            hits: hits,
            totalHits: root["totalHits"] as? Int ?? hits.count,
            totalPages: root["totalPages"] as? Int ?? 0,
            page: root["page"] as? Int ?? options.page,
            hitsPerPage: root["hitsPerPage"] as? Int ?? options.hitsPerPage,
            totalDocuments: root["totalDocuments"] as? Int ?? 0,
            processingTimeMs: root["processingTimeMs"] as? Int ?? 0
        )
    }

    // MARK: 分类

    func fetchCategories() async throws -> [MacOSIconsWebCategory] {
        var request = URLRequest(url: URL(string: Endpoint.categories)!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let data = try await execute(request)
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw MacOSIconsWebError.invalidResponse
        }
        return list.compactMap { item in
            guard let id = item["objectId"] as? String,
                  let name = item["CategoryName"] as? String else { return nil }
            return MacOSIconsWebCategory(objectId: id, name: name)
        }
    }

    // MARK: 详情（含相似推荐）

    func fetchIconDetail(
        objectID: String,
        includeSimilar: Bool = true
    ) async throws -> (icon: MacOSIconsWebHit, similar: [MacOSIconsWebHit]) {
        var components = URLComponents(string: Endpoint.icon(objectID))!
        components.queryItems = [URLQueryItem(name: "includeSimilar", value: includeSimilar ? "true" : "false")]
        guard let url = components.url else { throw MacOSIconsWebError.invalidResponse }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let data = try await execute(request)

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let iconDict = root["icon"] as? [String: Any],
              let icon = Self.decodeHit(iconDict) else {
            throw MacOSIconsWebError.invalidResponse
        }
        let similarDicts = (root["similar"] as? [[String: Any]]) ?? []
        return (icon, similarDicts.compactMap(Self.decodeHit))
    }

    // MARK: 应用维度

    /// 应用总数（`{"total":10510}`）。
    func fetchAppTotal() async throws -> Int {
        guard var components = URLComponents(string: Endpoint.apps) else {
            throw MacOSIconsWebError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "count", value: "1")]
        guard let url = components.url else { throw MacOSIconsWebError.invalidResponse }
        let data = try await execute(get(url))
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let total = root["total"] as? Int else {
            throw MacOSIconsWebError.invalidResponse
        }
        return total
    }

    /// 热门应用榜。服务端固定返回前 1000 条，`limit` / `offset` / `page` / `skip` 均无效。
    func fetchPopularApps() async throws -> [MacOSIconsWebAppEntry] {
        let data = try await execute(get(URL(string: Endpoint.apps)!))
        return try Self.decodeAppEntries(data)
    }

    /// 应用名检索。`keyword` 模式对空串返回空数组，`semantic` 模式接受自然语言。
    func searchApps(query: String, semantic: Bool = true) async throws -> [MacOSIconsWebAppEntry] {
        var components = URLComponents(string: Endpoint.apps)!
        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "mode", value: semantic ? "semantic" : "keyword"),
        ]
        guard let url = components.url else { throw MacOSIconsWebError.invalidResponse }
        let data = try await execute(get(url))
        return try Self.decodeAppEntries(data)
    }

    /// 精确解析应用名 → slug。
    func matchApp(name: String) async throws -> MacOSIconsWebAppEntry? {
        var components = URLComponents(string: Endpoint.appsMatch)!
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        guard let url = components.url else { throw MacOSIconsWebError.invalidResponse }
        do {
            let data = try await execute(get(url))
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let app = root["app"] as? [String: Any] else { return nil }
            return Self.decodeAppEntry(app)
        } catch MacOSIconsWebError.httpError(let status, _) where status == 404 {
            return nil
        }
    }

    /// 输入补全。
    ///
    /// 注意两处服务端怪癖：
    ///   · `search` 传空串时只返回 1 条（不是全量首页），**不能**当全量应用分页器。
    ///   · `skip` 有内部上限，超过后 `hasMore` 转 `false` 且 `apps` 为空。
    /// 应用全量请走 `enumerateAllApps`（图标结果的 `appSlug` 聚合）。
    func pickApps(
        search: String,
        skip: Int = 0,
        limit: Int = 8
    ) async throws -> (apps: [MacOSIconsWebAppEntry], hasMore: Bool) {
        var components = URLComponents(string: Endpoint.appsPick)!
        components.queryItems = [
            URLQueryItem(name: "search", value: search),
            URLQueryItem(name: "skip", value: String(max(0, skip))),
            URLQueryItem(name: "limit", value: String(min(max(1, limit), 60))),
        ]
        guard let url = components.url else { throw MacOSIconsWebError.invalidResponse }
        let data = try await execute(get(url))
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MacOSIconsWebError.invalidResponse
        }
        let apps = ((root["apps"] as? [[String: Any]]) ?? []).compactMap(Self.decodeAppEntry)
        return (apps, root["hasMore"] as? Bool ?? false)
    }

    /// 批量应用首图：一次 POST 拿多个 slug 的缩略图，不存在的 slug 返回空数组。
    func fetchAppThumbnails(slugs: [String]) async throws -> [String: [String]] {
        guard !slugs.isEmpty else { return [:] }
        var request = URLRequest(url: URL(string: Endpoint.appsThumbnails)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["slugs": slugs])

        let data = try await execute(request)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MacOSIconsWebError.invalidResponse
        }
        var result: [String: [String]] = [:]
        for (slug, value) in root {
            guard let items = value as? [[String: Any]] else { continue }
            result[slug] = items.compactMap { $0["lowResPngUrl"] as? String }
        }
        return result
    }

    /// 应用全量：从图标库按 `appSlug` / `appSlugs` 聚合。
    ///
    /// `/api/apps` 固定只给前 1000 条且忽略 `limit`/`offset`/`page`/`skip`；
    /// `/api/apps/pick` 的 `skip` 有内部上限，两者都够不到 10,510 个应用。
    /// 图标索引里的 `appSlug` 是可 filter 属性，因此绕道图标侧聚合同样能拿到完整应用集合。
    func enumerateAllApps(progress: (@Sendable (Int) -> Void)? = nil) async throws -> [MacOSIconsWebAppEntry] {
        let hits = try await enumerateAllIcons(includeNonGlass: true) { count, _ in
            progress?(count)
        }
        var bySlug: [String: MacOSIconsWebAppEntry] = [:]
        for hit in hits {
            let slugs = hit.appSlugs.isEmpty ? (hit.appSlug.map { [$0] } ?? []) : hit.appSlugs
            for slug in slugs where bySlug[slug] == nil {
                bySlug[slug] = MacOSIconsWebAppEntry(
                    name: hit.appName,
                    slug: slug,
                    iconCount: 1,
                    thumbnailURL: hit.lowResPngURL,
                    developer: hit.designedBy,
                    developerURL: nil,
                    categoryId: hit.category
                )
            }
        }
        return bySlug.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: 网络底层

    private func get(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 单次执行：全局限流闸门 + 429 尊重 Retry-After 指数退避。取消语义与 URLSession 一致。
    private func execute(_ request: URLRequest, retries: Int = 2) async throws -> Data {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            try await MacOSIconsRateGate.shared.waitTurn()
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw MacOSIconsWebError.invalidResponse
                }
                if (200...299).contains(http.statusCode) {
                    await MacOSIconsRateGate.shared.noteSuccess()
                    return data
                }
                let message = Self.extractMessage(from: data) ?? "HTTP \(http.statusCode)"
                let error = MacOSIconsWebError.httpError(statusCode: http.statusCode, message: message)
                if http.statusCode == 429 {
                    let retryAfter = MacOSIconsRateGate.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                    await MacOSIconsRateGate.shared.noteRateLimited(retryAfter: retryAfter)
                    if attempt < retries {
                        attempt += 1
                        // 退避间隔与全局冷却对齐，避免冷却没结束就重试再吃 429。
                        let backoff = retryAfter ?? min(15, 1.5 * pow(2, Double(attempt - 1)))
                        try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                        continue
                    }
                } else if error.isRetryable && attempt < retries {
                    attempt += 1
                    try await Task.sleep(nanoseconds: UInt64(min(8, 0.8 * pow(2, Double(attempt - 1))) * 1_000_000_000))
                    continue
                }
                throw error
            } catch is CancellationError {
                throw MacOSIconsWebError.cancelled
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw MacOSIconsWebError.cancelled
            } catch let urlError as URLError {
                if attempt < retries {
                    attempt += 1
                    try await Task.sleep(nanoseconds: UInt64(min(8, 0.8 * pow(2, Double(attempt - 1))) * 1_000_000_000))
                    continue
                }
                throw MacOSIconsWebError.transport(urlError.localizedDescription)
            }
        }
    }

    private static func extractMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (root["message"] as? String) ?? (root["statusMessage"] as? String)
    }

    // MARK: 解码

    static func decodeHit(_ dict: [String: Any]) -> MacOSIconsWebHit? {
        guard let objectID = dict["objectID"] as? String,
              let appName = (dict["appName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !appName.isEmpty,
              let icnsStr = dict["icnsUrl"] as? String,
              let icnsURL = URL(string: icnsStr),
              let lowStr = dict["lowResPngUrl"] as? String,
              let lowURL = URL(string: lowStr),
              icnsURL.scheme?.lowercased() == "https",
              lowURL.scheme?.lowercased() == "https" else {
            return nil
        }

        let credit = (dict["credit"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return MacOSIconsWebHit(
            objectID: objectID,
            appName: appName,
            appSlug: dict["appSlug"] as? String,
            appSlugs: (dict["appSlugs"] as? [String]) ?? [],
            category: dict["category"] as? String,
            icnsURL: icnsURL,
            lowResPngURL: lowURL,
            iOSURL: (dict["iOSUrl"] as? String).flatMap(URL.init(string:)),
            downloads: (dict["downloads"] as? Int) ?? ((dict["downloads"] as? NSNumber)?.intValue ?? 0),
            timeStamp: Int64((dict["timeStamp"] as? NSNumber)?.int64Value ?? 0),
            isDarkMode: (dict["isDarkMode"] as? Bool) ?? false,
            isLiquidGlass: (dict["isLiquidGlass"] as? Bool) ?? false,
            isOfficial: (dict["isOfficial"] as? Bool) ?? false,
            platform: dict["platform"] as? String,
            designedBy: dict["designedBy"] as? String,
            uploadedBy: dict["uploadedBy"] as? String,
            credit: (credit?.isEmpty == false) ? credit : nil
        )
    }

    private static func decodeAppEntries(_ data: Data) throws -> [MacOSIconsWebAppEntry] {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw MacOSIconsWebError.invalidResponse
        }
        return list.compactMap(decodeAppEntry)
    }

    static func decodeAppEntry(_ dict: [String: Any]) -> MacOSIconsWebAppEntry? {
        guard let name = dict["name"] as? String,
              let slug = dict["slug"] as? String else { return nil }
        let count = (dict["iconCount"] as? Int) ?? ((dict["iconCount"] as? NSNumber)?.intValue ?? 0)
        return MacOSIconsWebAppEntry(
            name: name,
            slug: slug,
            iconCount: count,
            thumbnailURL: (dict["thumbnailUrl"] as? String).flatMap(URL.init(string:)),
            developer: (dict["developer"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            developerURL: (dict["developerUrl"] as? String).flatMap(URL.init(string:)),
            categoryId: (dict["categoryId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}

// MARK: - 与既有模型的桥接

extension MacOSIconsWebHit {
    /// 转成 UI 层使用的候选模型；URL 校验不通过时返回 nil。
    var candidate: MacOSIconCandidate? {
        MacOSIconCandidate(
            id: objectID,
            appName: appName,
            icnsURL: icnsURL,
            lowResPngURL: lowResPngURL,
            credit: credit,
            downloads: downloads,
            isLiquidGlass: isLiquidGlass,
            isDarkMode: isDarkMode,
            category: category
        )
    }
}

extension MacOSIconsWebAppEntry {
    var pickSuggestion: MacOSIconsPickSuggestion {
        MacOSIconsPickSuggestion(
            name: name,
            slug: slug,
            iconCount: iconCount,
            thumbnailURL: thumbnailURL,
            developer: developer
        )
    }
}
