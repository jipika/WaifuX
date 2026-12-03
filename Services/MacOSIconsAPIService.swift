import AppKit
import CFNetwork
import CryptoKit
import Foundation

// MARK: - macOSicons API 服务（含 30 天合规磁盘缓存、多 Key 轮换、请求去重）

enum MacOSIconsAPIError: LocalizedError {
    case invalidResponse
    case timeout
    case httpError(statusCode: Int, message: String)
    case network(String)
    case invalidImageAsset
    case assetTooLarge

    var isRetryable: Bool {
        switch self {
        case .timeout, .network:
            return true
        case .httpError(let status, _):
            return status == 408 || status >= 500
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return t("iconStudio.error.invalidResponse")
        case .timeout:
            return t("iconStudio.error.timeout")
        case .httpError(let code, let message):
            if code == 429 {
                return t("iconStudio.error.rateLimited")
            }
            if code == 401 || code == 403 {
                return t("iconStudio.error.unauthorized")
            }
            return "HTTP \(code): \(message)"
        case .network(let message):
            return message
        case .invalidImageAsset:
            return t("iconStudio.error.invalidImageAsset")
        case .assetTooLarge:
            return t("iconStudio.error.assetTooLarge")
        }
    }
}

private struct DiskSearchCachePayload: Codable {
    let cachedAt: Date
    let icons: [MacOSIconCandidate]
}

private actor SearchDeduplicator {
    struct Key: Hashable {
        let query: String
        let style: IconStyleFilter
    }

    private var inflight: [Key: Task<[MacOSIconCandidate], Error>] = [:]

    func task(for key: Key, create: @Sendable () -> Task<[MacOSIconCandidate], Error>) -> (task: Task<[MacOSIconCandidate], Error>, isNew: Bool) {
        if let existing = inflight[key] {
            return (existing, false)
        }
        let task = create()
        inflight[key] = task
        return (task, true)
    }

    func finish(_ key: Key) {
        inflight.removeValue(forKey: key)
    }
}

final class MacOSIconsAPIService: @unchecked Sendable {
    static let shared = MacOSIconsAPIService()

    /// ToS 规定搜索结果最多缓存 30 天。
    static let maxCacheTTL: TimeInterval = 30 * 24 * 3600
    static let maxAssetBytes: Int64 = 20 * 1024 * 1024

    /// 官方计量接口（`x-api-key`，免费档 50 次/月），仅在用户显式配置 Key 时使用。
    private static let meteredSearchEndpoint = "https://api.macosicons.com/api/v1/search"

    /// 免 Key 的同源通道：站点自己的 `/api/*`，额度不归用户账户计。
    private let webChannel = MacOSIconsWebChannel.shared

    private let session: URLSession
    private let directSession: URLSession
    private let deduplicator = SearchDeduplicator()
    private let fileLock = NSLock()
    private let cacheRootURL: URL
    private let assetCacheURL: URL

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        config.httpMaximumConnectionsPerHost = 4
        self.session = URLSession(configuration: config)

        let directConfig = URLSessionConfiguration.ephemeral
        directConfig.connectionProxyDictionary = [:]
        directConfig.timeoutIntervalForRequest = 10
        directConfig.timeoutIntervalForResource = 20
        directConfig.httpMaximumConnectionsPerHost = 4
        directConfig.waitsForConnectivity = false
        self.directSession = URLSession(configuration: directConfig)

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let base = caches.appendingPathComponent("WaifuX", isDirectory: true)
        self.cacheRootURL = base.appendingPathComponent("IconStudioSearchCache", isDirectory: true)
        self.assetCacheURL = base.appendingPathComponent("IconStudioAssets", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheRootURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: assetCacheURL, withIntermediateDirectories: true)
    }

    // MARK: - 30 天磁盘缓存读取（零 API 消耗）

    func cachedSearchResult(
        queries: [String],
        style: IconStyleFilter,
        now: Date = Date()
    ) -> [MacOSIconCandidate]? {
        let queryStyle = style == .dark ? IconStyleFilter.all : style
        for query in queries {
            if let hit = loadCachedQuery(query, style: queryStyle, now: now), !hit.isEmpty {
                return IconSearchRanker.rankAndDeduplicate(hit, queries: queries, preferDark: style == .dark)
            }
        }
        return nil
    }

    func searchCacheStats() -> (entryCount: Int, bytes: Int64) {
        fileLock.lock()
        defer { fileLock.unlock() }
        let urls = (try? FileManager.default.contentsOfDirectory(at: cacheRootURL, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var totalBytes: Int64 = 0
        for url in urls {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                totalBytes += Int64(size)
            }
        }
        return (urls.count, totalBytes)
    }

    func clearSearchCache() {
        fileLock.lock()
        defer { fileLock.unlock() }
        if let urls = try? FileManager.default.contentsOfDirectory(at: cacheRootURL, includingPropertiesForKeys: nil) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        if let assets = try? FileManager.default.contentsOfDirectory(at: assetCacheURL, includingPropertiesForKeys: nil) {
            for url in assets { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: - 搜索（优先命中缓存，支持强制刷新）

    func searchIcons(
        queries: [String],
        style: IconStyleFilter,
        forceRefresh: Bool = false
    ) async throws -> (icons: [MacOSIconCandidate], fromCache: Bool) {
        let normalizedQueries = queries
            .map(IconSearchRanker.normalizedQuery)
            .filter { !$0.isEmpty }
        guard !normalizedQueries.isEmpty else { return ([], false) }

        if !forceRefresh, let cached = cachedSearchResult(queries: normalizedQueries, style: style) {
            return (cached, true)
        }

        // `.dark` 筛选请求底层拉取 `.all` 结果并优先排序暗色图标，最大化复用缓存
        let remoteStyle: IconStyleFilter = style == .dark ? .all : style
        var combined: [MacOSIconCandidate] = []
        var lastError: Error?

        for query in normalizedQueries.prefix(3) {
            try Task.checkCancellation()
            do {
                let hits = try await searchSingleQuery(query, style: remoteStyle, forceRefresh: forceRefresh)
                combined.append(contentsOf: hits)
                if IconSearchRanker.hasStrongMatch(combined, query: query) || combined.count >= 12 {
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                // 配额/Key 缺失等非重试错误立即上抛，不继续烧其它别名
                if error is IconStudioQuotaError {
                    throw error
                }
                if case MacOSIconsAPIError.httpError(let code, _) = error, code == 401 || code == 403 || code == 429 {
                    // 429 是站点级限流，换别名继续打只会加剧，立即上抛。
                    throw error
                }
            }
        }

        if combined.isEmpty, let lastError {
            throw lastError
        }

        let ranked = IconSearchRanker.rankAndDeduplicate(
            combined,
            queries: normalizedQueries,
            preferDark: style == .dark
        )
        return (ranked, false)
    }

    private func searchSingleQuery(
        _ query: String,
        style: IconStyleFilter,
        forceRefresh: Bool
    ) async throws -> [MacOSIconCandidate] {
        if !forceRefresh, let cached = loadCachedQuery(query, style: style) {
            return cached
        }

        let dedupKey = SearchDeduplicator.Key(query: query.lowercased(), style: style)
        let (task, isNew) = await deduplicator.task(for: dedupKey) {
            Task<[MacOSIconCandidate], Error> {
                try await self.performRemoteSearch(query: query, style: style)
            }
        }

        do {
            let results = try await task.value
            if isNew {
                await deduplicator.finish(dedupKey)
                if !results.isEmpty {
                    saveCachedQuery(results, query: query, style: style)
                }
            }
            return results
        } catch {
            if isNew {
                await deduplicator.finish(dedupKey)
            }
            throw error
        }
    }

    private func performRemoteSearch(query: String, style: IconStyleFilter) async throws -> [MacOSIconCandidate] {
        // 未配置 Key → 走同源 Web 通道（免额度）；配置了 Key → 走官方计量接口。
        let configuredKeys = IconStudioKeychainStore.shared.loadKeys()
        if configuredKeys.isEmpty {
            return try await performWebChannelSearch(query: query, style: style)
        }
        return try await performMeteredSearch(query: query, style: style)
    }

    /// 同源 Web 通道搜索：`macosicons.com/api/search`，不需要 `x-api-key`。
    ///
    /// 单查询命中不足且分页还有余量时，继续翻页补齐，
    /// 避免「结果很多但第一页只有 5 条」这种别名场景拿不到可用候选。
    private func performWebChannelSearch(
        query: String,
        style: IconStyleFilter
    ) async throws -> [MacOSIconCandidate] {
        let filters: [String] = {
            switch style {
            case .liquidGlass:
                return [MacOSIconsSearchOptions.liquidGlass(true)]
            case .all, .dark:
                return []
            }
        }()

        var collected: [MacOSIconCandidate] = []
        var page = 1
        var totalPages = 1

        repeat {
            try Task.checkCancellation()
            let options = MacOSIconsSearchOptions(
                hitsPerPage: MacOSIconsSearchOptions.maxHitsPerPage,
                page: page,
                filters: filters,
                sort: ["timeStamp:desc"]
            )
            let result: MacOSIconsWebPage
            do {
                result = try await webChannel.search(query: query, options: options)
            } catch MacOSIconsWebError.cancelled {
                throw CancellationError()
            } catch MacOSIconsWebError.httpError(let code, let message) {
                // 保留 HTTP 状态码（尤其是 429），让上层别名循环与批量匹配的限流熔断生效。
                throw MacOSIconsAPIError.httpError(statusCode: code, message: message)
            } catch let error as MacOSIconsWebError {
                throw MacOSIconsAPIError.network(error.localizedDescription)
            }

            totalPages = result.totalPages
            collected.append(contentsOf: result.hits.compactMap(\.candidate))

            // 够用就停：满 50 条或已无更多页。
            if collected.count >= 50 || result.hits.isEmpty || page >= totalPages {
                break
            }
            page += 1
        } while page <= 3

        return collected
    }

    /// 官方计量接口搜索（消耗用户 Key 的月度额度）。
    private func performMeteredSearch(query: String, style: IconStyleFilter) async throws -> [MacOSIconCandidate] {
        let options: [String: Any] = [
            "hitsPerPage": 150,
            "page": 1,
            "filters": style.searchFilterQuery.map { [$0] } ?? [],
        ]
        let body = try JSONSerialization.data(withJSONObject: [
            "query": query,
            "searchOptions": options,
        ])

        var request = URLRequest(url: URL(string: Self.meteredSearchEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let data = try await executeAuthorizedRequest(request, explicitKey: nil)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hits = json["hits"] as? [Any] else {
            throw MacOSIconsAPIError.invalidResponse
        }

        let decoded = Self.decodeMeteredHits(hits, style: style)
        if decoded.isEmpty {
            return try await performWebChannelSearch(query: query, style: style)
        }
        return decoded
    }

    // MARK: - 免 Key 应用名补全参考（非官方辅助）

    func fetchPickSuggestions(query: String) async -> [MacOSIconsPickSuggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        do {
            // 同源通道的 pick 与旧端点同形，但少了 cookie/UA 依赖。
            let result = try await webChannel.pickApps(search: trimmed, skip: 0, limit: 8)
            let mapped = result.apps.map(\.pickSuggestion)
            return Self.filterRelevantPickSuggestions(mapped, for: trimmed)
        } catch {
            return []
        }
    }

    /// 过滤 macOSicons `/api/apps/pick` 返回的无关推荐，仅保留真正与搜索词匹配的条目并按相关度排序。
    static func filterRelevantPickSuggestions(
        _ suggestions: [MacOSIconsPickSuggestion],
        for query: String
    ) -> [MacOSIconsPickSuggestion] {
        let foldLocale = Locale(identifier: "en_US_POSIX")
        let cleanQuery = IconSearchRanker.normalizedQuery(query)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: foldLocale)
            .lowercased()
        let normQuery = IconSearchRanker.normalizeMatchToken(cleanQuery).lowercased()
        guard !normQuery.isEmpty else { return [] }

        let rawWords = cleanQuery
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        let queryWords = rawWords.filter { $0.count >= 2 }
        let significantWords = rawWords.filter { $0.count >= 3 }
        let matchTokens = significantWords.isEmpty ? queryWords : significantWords

        var ranked: [(suggestion: MacOSIconsPickSuggestion, tier: Int)] = []
        for item in suggestions {
            let normName = IconSearchRanker.normalizeMatchToken(item.name).lowercased()
            let normSlug = IconSearchRanker.normalizeMatchToken(item.slug).lowercased()
            let candidateWords = (item.name + " " + item.slug)
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: foldLocale)
                .lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)

            let tier: Int?
            if normName == normQuery || normSlug == normQuery {
                tier = 0
            } else if normName.hasPrefix(normQuery) || normSlug.hasPrefix(normQuery) {
                tier = 1
            } else if normName.contains(normQuery)
                || normSlug.contains(normQuery)
                || (normName.count >= 3 && normQuery.contains(normName))
                || matchTokens.contains(where: { qToken in
                    candidateWords.contains(where: { $0 == qToken || $0.hasPrefix(qToken) })
                }) {
                tier = 2
            } else {
                tier = nil
            }

            if let tier {
                ranked.append((item, tier))
            }
        }

        ranked.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.suggestion.iconCount != rhs.suggestion.iconCount {
                return lhs.suggestion.iconCount > rhs.suggestion.iconCount
            }
            return lhs.suggestion.name < rhs.suggestion.name
        }
        return ranked.map(\.suggestion)
    }

    // MARK: - 测试连接（不强制写入 Keychain）

    func testAPIKey(_ rawKey: String) async throws -> Int {
        guard let cleanKey = IconStudioKeychainStore.normalizedKey(rawKey) else {
            throw IconStudioQuotaError.apiKeyMissing
        }
        var request = URLRequest(url: URL(string: Self.meteredSearchEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": "Safari",
            "searchOptions": ["hitsPerPage": 5, "page": 1],
        ])

        let data = try await executeAuthorizedRequest(request, explicitKey: cleanKey)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hits = json["hits"] as? [Any] else {
            throw MacOSIconsAPIError.invalidResponse
        }
        return json["totalHits"] as? Int ?? hits.count
    }

    // MARK: - 下载高分辨率图标（.icns / .png）

    func downloadIconImage(from url: URL) async throws -> (image: NSImage, fileURL: URL) {
        guard MacOSIconCandidate.isSafeHTTPSURL(url) else {
            throw MacOSIconsAPIError.invalidImageAsset
        }

        let ext = url.pathExtension.isEmpty ? "icns" : url.pathExtension.lowercased()
        let digest = IconStudioAPIQuotaTracker.keyDigest(url.absoluteString)
        let localURL = assetCacheURL.appendingPathComponent("\(digest).\(ext)")

        if FileManager.default.fileExists(atPath: localURL.path),
           let cachedImage = NSImage(contentsOf: localURL) {
            return (cachedImage, localURL)
        }

        let data: Data
        if Self.hasSystemProxyConfigured() {
            data = try await Self.fetchAssetDataWithHedge(
                hedgeDelayNanoseconds: 2_500_000_000,
                directFetch: {
                    try await self.performAssetDownload(from: url, using: self.directSession, timeout: 15)
                },
                proxyFetch: {
                    try await self.performAssetDownload(from: url, using: self.session, timeout: 30)
                }
            )
        } else {
            data = try await performAssetDownload(from: url, using: session, timeout: 25)
        }

        guard let image = NSImage(data: data) else {
            throw MacOSIconsAPIError.invalidImageAsset
        }

        try? data.write(to: localURL, options: .atomic)
        return (image, localURL)
    }

    private func performAssetDownload(
        from url: URL,
        using targetSession: URLSession,
        timeout: TimeInterval
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await targetSession.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .timedOut {
            throw MacOSIconsAPIError.timeout
        } catch {
            throw MacOSIconsAPIError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw MacOSIconsAPIError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw MacOSIconsAPIError.httpError(statusCode: http.statusCode, message: HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
        guard Int64(data.count) <= Self.maxAssetBytes else {
            throw MacOSIconsAPIError.assetTooLarge
        }
        return data
    }

    static func hasSystemProxyConfigured() -> Bool {
        let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
        return proxyConfigured(in: settings)
    }

    private static func proxyConfigured(in settings: [String: Any]) -> Bool {
        let keys = ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
        if keys.contains(where: { (settings[$0] as? NSNumber)?.boolValue == true }) {
            return true
        }
        for key in ["__SCOPED__", "__SUPPLEMENTAL__"] {
            if let scopes = settings[key] as? [String: [String: Any]],
               scopes.values.contains(where: { proxyConfigured(in: $0) }) {
                return true
            }
            if let scopes = settings[key] as? [[String: Any]],
               scopes.contains(where: { proxyConfigured(in: $0) }) {
                return true
            }
        }
        return false
    }

    /// 系统代理下对 S3 图标下载做直连优先 + 延迟代理对冲：
    /// 解决部分代理链路下 `s3-new.macosicons.com` 长时间卡死/超时，同时兼容必须走代理的网络。
    static func fetchAssetDataWithHedge(
        hedgeDelayNanoseconds: UInt64 = 2_500_000_000,
        directFetch: @escaping @Sendable () async throws -> Data,
        proxyFetch: @escaping @Sendable () async throws -> Data
    ) async throws -> Data {
        enum AttemptOutcome: Sendable {
            case data(Data)
            case directFailed(Error)
            case hedgeTimerFired
            case proxyFailed(Error)
        }

        return try await withThrowingTaskGroup(of: AttemptOutcome.self) { group in
            group.addTask {
                do {
                    return .data(try await directFetch())
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    return .directFailed(error)
                }
            }

            group.addTask {
                try? await Task.sleep(nanoseconds: hedgeDelayNanoseconds)
                return .hedgeTimerFired
            }

            var proxyLaunched = false
            var activeFetches = 1
            var lastError: Error?

            while let outcome = try await group.next() {
                try Task.checkCancellation()
                switch outcome {
                case .data(let data):
                    group.cancelAll()
                    return data
                case .directFailed(let error):
                    lastError = error
                    activeFetches -= 1
                    if !proxyLaunched {
                        proxyLaunched = true
                        activeFetches += 1
                        group.addTask {
                            do {
                                return .data(try await proxyFetch())
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                if Task.isCancelled { throw CancellationError() }
                                return .proxyFailed(error)
                            }
                        }
                    }
                    if activeFetches == 0 {
                        group.cancelAll()
                        throw lastError ?? MacOSIconsAPIError.invalidImageAsset
                    }
                case .hedgeTimerFired:
                    if !proxyLaunched {
                        proxyLaunched = true
                        activeFetches += 1
                        group.addTask {
                            do {
                                return .data(try await proxyFetch())
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                if Task.isCancelled { throw CancellationError() }
                                return .proxyFailed(error)
                            }
                        }
                    }
                case .proxyFailed(let error):
                    lastError = error
                    activeFetches -= 1
                    if activeFetches == 0 {
                        group.cancelAll()
                        throw lastError ?? MacOSIconsAPIError.invalidImageAsset
                    }
                }
            }

            throw lastError ?? MacOSIconsAPIError.invalidImageAsset
        }
    }

    // MARK: - 授权请求执行与重试

    private func executeAuthorizedRequest(_ baseRequest: URLRequest, explicitKey: String?) async throws -> Data {
        let configuredKeys = IconStudioKeychainStore.shared.loadKeys()
        let exhaustedKeys = Set<String>()
        var cooledKeys = Set<String>()
        var retries = 0
        var last429RetryAfter: TimeInterval?

        while true {
            try Task.checkCancellation()
            let key: String
            if let explicitKey {
                key = explicitKey
            } else {
                // 月度配额耗尽的 Key 与本轮 429 冷却中的 Key 都跳过。
                key = try IconStudioAPIQuotaTracker.shared.pickAuthorizedKey(
                    from: configuredKeys,
                    excluding: exhaustedKeys.union(cooledKeys)
                )
            }

            var req = baseRequest
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("application/json", forHTTPHeaderField: "Accept")

            do {
                try await MacOSIconsRateGate.shared.waitTurn()
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw MacOSIconsAPIError.invalidResponse
                }

                if explicitKey == nil {
                    IconStudioAPIQuotaTracker.shared.recordRequest(
                        for: key,
                        keysCount: max(1, configuredKeys.count)
                    )
                }

                if http.statusCode == 200 {
                    await MacOSIconsRateGate.shared.noteSuccess()
                    return data
                }

                let message = Self.extractErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
                if http.statusCode == 429 {
                    let retryAfter = MacOSIconsRateGate.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                    last429RetryAfter = retryAfter
                    await MacOSIconsRateGate.shared.noteRateLimited(retryAfter: retryAfter)
                    if explicitKey == nil && configuredKeys.count > 1 {
                        // 换 Key 前先等全局冷却，避免无间隔连打加剧限流。
                        cooledKeys.insert(key)
                        let othersAvailable = configuredKeys.contains { !cooledKeys.contains($0) && !exhaustedKeys.contains($0) }
                        if othersAvailable {
                            continue
                        }
                    }
                    // 单 Key 或全部 Key 冷却中：退避后重试一次，再失败上抛。
                    if retries < 1 {
                        retries += 1
                        let backoff = retryAfter ?? 3
                        try await Task.sleep(nanoseconds: UInt64(min(30, backoff) * 1_000_000_000))
                        cooledKeys.removeAll()
                        continue
                    }
                }
                throw MacOSIconsAPIError.httpError(statusCode: http.statusCode, message: message)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .timedOut {
                if retries < 1 {
                    retries += 1
                    try await Task.sleep(nanoseconds: 800_000_000)
                    continue
                }
                throw MacOSIconsAPIError.timeout
            } catch let apiError as MacOSIconsAPIError {
                if apiError.isRetryable && retries < 1 {
                    retries += 1
                    try await Task.sleep(nanoseconds: 800_000_000)
                    continue
                }
                throw apiError
            } catch let quotaError as IconStudioQuotaError {
                // 所有 Key 都在 429 冷却中时，上抛限流错误而非配额耗尽。
                if case .quotaExhausted = quotaError, !cooledKeys.isEmpty {
                    let retryAfter = last429RetryAfter ?? 3
                    throw MacOSIconsAPIError.httpError(statusCode: 429, message: "retry after \(Int(retryAfter))s")
                }
                throw quotaError
            } catch {
                throw MacOSIconsAPIError.network(error.localizedDescription)
            }
        }
    }

    // MARK: - 响应解码 & 磁盘缓存助手

    private static func decodeMeteredHits(
        _ hits: [Any],
        style: IconStyleFilter
    ) -> [MacOSIconCandidate] {
        hits.compactMap { raw -> MacOSIconCandidate? in
            guard let dict = raw as? [String: Any],
                  let appName = (dict["appName"] as? String) ?? (dict["name"] as? String),
                  let icnsStr = dict["icnsUrl"] as? String,
                  let icnsURL = URL(string: icnsStr),
                  let previewStr = dict["lowResPngUrl"] as? String,
                  let previewURL = URL(string: previewStr) else {
                return nil
            }

            let isLG = parseBool(dict["isLiquidGlass"])
            let isDark = parseBool(dict["isDarkMode"])
            if style == .liquidGlass && dict["isLiquidGlass"] != nil {
                guard isLG else { return nil }
            }

            let credit: String?
            if let str = dict["credit"] as? String {
                credit = str
            } else if let obj = dict["credit"] as? [String: Any] {
                credit = (obj["credit"] as? String) ?? (obj["name"] as? String)
            } else if let users = dict["users"] as? [String: Any] {
                credit = users["credit"] as? String
            } else {
                credit = nil
            }

            let objectID = (dict["objectID"] as? String) ?? (dict["id"] as? String)
            let downloads = parseInt(dict["downloads"]) ?? 0
            let category = dict["category"] as? String

            return MacOSIconCandidate(
                id: objectID,
                appName: appName,
                icnsURL: icnsURL,
                lowResPngURL: previewURL,
                credit: credit,
                downloads: downloads,
                isLiquidGlass: isLG,
                isDarkMode: isDark,
                category: category
            )
        }
    }

    private static func parseInt(_ value: Any?) -> Int? {
        if let intVal = value as? Int { return intVal }
        if let num = value as? NSNumber { return num.intValue }
        if let str = value as? String { return Int(str) }
        return nil
    }

    private static func parseBool(_ value: Any?) -> Bool {
        if let boolVal = value as? Bool { return boolVal }
        if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return num.boolValue
        }
        return false
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (dict["message"] as? String) ?? (dict["statusMessage"] as? String)
    }

    private func cacheFileURL(query: String, style: IconStyleFilter) -> URL {
        let key = "\(IconSearchRanker.normalizedQuery(query).lowercased())|\(style.rawValue)"
        let digest = IconStudioAPIQuotaTracker.keyDigest(key)
        return cacheRootURL.appendingPathComponent("\(digest).json")
    }

    private func loadCachedQuery(
        _ query: String,
        style: IconStyleFilter,
        now: Date = Date()
    ) -> [MacOSIconCandidate]? {
        let url = cacheFileURL(query: query, style: style)
        fileLock.lock()
        defer { fileLock.unlock() }
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(DiskSearchCachePayload.self, from: data) else {
            return nil
        }
        guard now.timeIntervalSince(payload.cachedAt) <= Self.maxCacheTTL else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return payload.icons
    }

    private func saveCachedQuery(_ icons: [MacOSIconCandidate], query: String, style: IconStyleFilter) {
        let url = cacheFileURL(query: query, style: style)
        let payload = DiskSearchCachePayload(cachedAt: Date(), icons: icons)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        fileLock.lock()
        try? data.write(to: url, options: .atomic)
        fileLock.unlock()
    }
}
