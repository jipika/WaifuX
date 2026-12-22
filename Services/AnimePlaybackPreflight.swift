import Foundation
import CFNetwork
import OSLog
import os

/// 动漫模块智能网络路由策略：
/// - 默认开启「优先直连（绕过系统代理），失败自动回退系统代理」，既解决国内动漫源/CDN 被海外代理出口
///   403 或拖慢的问题，又兼容 `lzizy` 等直连超时站以及海外用户挂回国 VPN 的场景。
/// - 绝不在任何 singleton `init()` 中读取 UserDefaults；所有偏好按需读取。
enum AnimeNetworkRouting {
    static let preferDirectDefaultsKey = "anime_direct_first_enabled"

    private static let cacheTTL: TimeInterval = 15 * 60
    private static let routeLock = OSAllocatedUnfairLock(initialState: [String: Date]())
    private static let logger = Logger(subsystem: "com.waifux.app", category: "AnimeNetworkRouting")

    /// 是否优先绕过系统代理直连（默认 true）。
    static var preferDirect: Bool {
        if let value = WaifuXPreferences.shared.object(forKey: preferDirectDefaultsKey) as? Bool {
            return value
        }
        return true
    }

    /// 检测当前 macOS 系统代理（HTTP/HTTPS/SOCKS/PAC）是否开启。仅只读查询，不修改任何系统设置。
    static func isSystemProxyConfigured() -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return false
        }
        let keys: [String] = [
            kCFNetworkProxiesHTTPEnable as String,
            kCFNetworkProxiesHTTPSEnable as String,
            kCFNetworkProxiesSOCKSEnable as String,
            kCFNetworkProxiesProxyAutoConfigEnable as String
        ]
        return keys.contains { (settings[$0] as? NSNumber)?.intValue == 1 }
    }

    /// 本次请求是否应优先尝试直连绕过系统代理。
    static func shouldTryDirectFirst(for url: URL?) -> Bool {
        guard preferDirect, isSystemProxyConfigured() else { return false }
        if let host = url?.host?.lowercased(), hostPrefersProxy(host) {
            return false
        }
        return true
    }

    /// 返回请求路由尝试顺序：`true` = 绕过系统代理直连，`false` = 跟随系统代理。
    static func attemptOrder(for url: URL?) -> [Bool] {
        guard isSystemProxyConfigured() else { return [true] }
        if !preferDirect { return [false, true] }
        if let host = url?.host?.lowercased(), hostPrefersProxy(host) {
            return [false, true]
        }
        return [true, false]
    }

    /// 记录某个 host 在本会话中「直连失败但系统代理可用」，后续 15 分钟内直接走系统代理避免重复等待。
    static func markHostPrefersProxy(_ host: String?) {
        guard let normalized = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return }
        routeLock.withLock { cache in
            cache[normalized] = Date()
        }
        logger.notice("route_cache_mark_proxy host=\(normalized, privacy: .public)")
    }

    /// 记录某个 host 直连可用，清除先前可能残留的偏好代理记录。
    static func markHostDirectOK(_ host: String?) {
        guard let normalized = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return }
        routeLock.withLock { cache in
            _ = cache.removeValue(forKey: normalized)
        }
    }

    static func hostPrefersProxy(_ host: String) -> Bool {
        let normalized = host.lowercased()
        let now = Date()
        return routeLock.withLock { cache in
            guard let timestamp = cache[normalized] else { return false }
            if now.timeIntervalSince(timestamp) > cacheTTL {
                cache.removeValue(forKey: normalized)
                return false
            }
            return true
        }
    }

    static func clearSessionRouteCache() {
        routeLock.withLock { $0.removeAll() }
    }
}

/// 播放前预探测：在把 URL 交给 AVPlayer 之前，用轻量请求确认媒体真的可取。
/// - m3u8：取播放列表正文（#EXTM3U），master 则跟最佳 variant，再对首个分片做小 Range GET。
/// - mp4 等直链：Range GET 前 64KB，确认 2xx/206 且正文不是 HTML。
/// - 根据 `AnimeNetworkRouting` 智能选择路由顺序（默认优先直连，失败自动回退系统代理）。
///   若当前启用了系统代理且直连验证通过，则标记 `needsDirectRelay`，由播放侧走回环直连中继。
/// 探测只做只读 GET，不改系统代理；所有请求带解析阶段的请求头（Referer/UA/Cookie）。
enum AnimePlaybackPreflight {
    private static let logger = Logger(subsystem: "com.waifux.app", category: "AnimePreflight")

    struct Verdict {
        /// 可交给播放器（探测通过，或证据不足但值得试播）。
        var playable: Bool
        /// 是否真正读取并校验了媒体正文/分片（用于区分“实测验通”与“证据不足兜底放行”）。
        var verified: Bool = false
        /// 直连验证通过且系统当前启用了代理：播放需走 DirectHLSRelay 绕开代理。
        var needsDirectRelay: Bool = false
        /// 探测确认失败的原因（供日志/恢复链决策；playable=true 时为 nil）。
        var failure: String?
        /// 探测确认过的最终媒体 URL（master m3u8 展开后的 media playlist；其余为原 URL）。
        var resolvedURL: URL?
        /// 探测阶段抓到的播放列表正文（下载引擎可复用，避免二次请求）。
        var playlistBody: Data?

        static let pass = Verdict(playable: true)
        static func fail(_ reason: String) -> Verdict { Verdict(playable: false, failure: reason) }
    }

    private struct FetchResult {
        let body: Data
        let status: Int
        let url: URL
        let mime: String
    }

    private enum FetchError: Error { case http(Int), notHTTP, tooLarge, transport(Error) }

    /// 单候选探测预算：整体 ~8s。证据不足（超时/网络错误）不判死，交给播放器兜底。
    static func check(_ source: VideoSource, timeout: TimeInterval = 8) async -> Verdict {
        guard let url = URL(string: source.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return .fail("invalid-url")
        }
        if url.isFileURL { return Verdict(playable: true, verified: true) }
        let headers = source.httpHeaders ?? [:]
        let isHLS = source.type.lowercased() == "m3u8" || url.pathExtension.lowercased() == "m3u8"
        let deadline = Date().addingTimeInterval(timeout)

        if isHLS {
            return await checkHLS(url: url, headers: headers, deadline: deadline)
        }
        return await checkDirect(url: url, headers: headers, deadline: deadline)
    }

    // MARK: - HLS

    private static func checkHLS(url: URL, headers: [String: String], deadline: Date) async -> Verdict {
        let proxyConfigured = AnimeNetworkRouting.isSystemProxyConfigured()
        let routes = AnimeNetworkRouting.attemptOrder(for: url)
        var lastFailureReason: String?
        var hardFailureCode: Int?

        for (index, useDirect) in routes.enumerated() {
            guard Date() < deadline else { break }
            let remaining = deadline.timeIntervalSinceNow
            let routeBudget = index + 1 < routes.count ? min(4.5, max(1.5, remaining * 0.55)) : remaining
            let routeDeadline = Date().addingTimeInterval(routeBudget)

            let fetchedResult = await fetchPlaylist(url: url, headers: headers, direct: useDirect, deadline: routeDeadline)
            switch fetchedResult {
            case .success(let fetched):
                var verdict = await validatePlaylist(fetched, headers: headers, direct: useDirect, deadline: routeDeadline)
                if verdict.playable {
                    if useDirect {
                        AnimeNetworkRouting.markHostDirectOK(url.host)
                        if proxyConfigured {
                            verdict.needsDirectRelay = true
                            logger.notice("preflight_direct_relay host=\(url.host ?? "?", privacy: .public) mode=direct-first")
                        }
                    } else if index > 0 && routes.first == true {
                        AnimeNetworkRouting.markHostPrefersProxy(url.host)
                        logger.notice("preflight_fallback_proxy host=\(url.host ?? "?", privacy: .public)")
                    }
                    return verdict
                }
                // 当前路由在播放列表或首分片层被拒（如 403/非 HLS）：若有备用路由，继续试下一条路由。
                lastFailureReason = verdict.failure
                if let failure = verdict.failure, failure.hasSuffix("-404") || failure.hasSuffix("-410") {
                    hardFailureCode = failure.hasSuffix("-404") ? 404 : 410
                }
            case .failure(let error):
                if case FetchError.http(let code) = error {
                    lastFailureReason = "playlist-http-\(code)"
                    if code == 404 || code == 410 { hardFailureCode = code }
                } else {
                    lastFailureReason = nil
                }
            }
        }

        if let code = hardFailureCode {
            return .fail("playlist-http-\(code)")
        }
        if let reason = lastFailureReason,
           reason == "playlist-not-hls" || reason == "variant-not-hls" || reason == "playlist-empty-master" || reason == "playlist-no-segments"
            || reason.contains("-401") || reason.contains("-403") || reason.contains("-5") {
            return .fail(reason)
        }
        // 两条路由均因超时/传输波动未出明确结论：不判死，交给播放器兜底，但不标 verified。
        return .pass
    }

    private static func validatePlaylist(_ fetched: FetchResult, headers: [String: String],
                                         direct: Bool, deadline: Date) async -> Verdict {
        guard isPlaylist(fetched.body) else {
            // 200 但正文是 HTML/其它：这不是媒体，判死（广告页/防盗链页的典型形态）。
            return .fail("playlist-not-hls")
        }
        let text = String(decoding: fetched.body, as: UTF8.self)
        // master playlist：跟 BANDWIDTH 最高的 variant（Kazumi bestVariant 同款）。
        if text.contains("#EXT-X-STREAM-INF") {
            guard let variant = bestVariantURL(in: text, base: fetched.url) else {
                return .fail("playlist-empty-master")
            }
            guard Date() < deadline else { return passWith(fetched, verified: true) }
            let nested = await fetchPlaylist(url: variant, headers: headers, direct: direct, deadline: deadline)
            switch nested {
            case .success(let media):
                guard isPlaylist(media.body) else { return .fail("variant-not-hls") }
                var verdict = await checkFirstSegment(playlist: media, headers: headers, direct: direct, deadline: deadline)
                if verdict.playable { verdict.resolvedURL = media.url; verdict.playlistBody = media.body }
                return verdict
            case .failure(let error):
                if case FetchError.http(let code) = error, [401, 403, 404, 410].contains(code) || code >= 500 {
                    return .fail("variant-http-\(code)")
                }
                // variant 网络波动但 master 有效：不判死。
                return passWith(fetched, verified: false)
            }
        }
        var verdict = await checkFirstSegment(playlist: fetched, headers: headers, direct: direct, deadline: deadline)
        if verdict.playable { verdict.resolvedURL = fetched.url; verdict.playlistBody = fetched.body }
        return verdict
    }

    private static func passWith(_ fetched: FetchResult, verified: Bool) -> Verdict {
        var verdict = Verdict(playable: true, verified: verified)
        verdict.resolvedURL = fetched.url
        verdict.playlistBody = fetched.body
        return verdict
    }

    /// 首个分片小 Range GET：确认分片真的能下（防盗链在分片层拦截的站很多）。
    private static func checkFirstSegment(playlist: FetchResult, headers: [String: String],
                                          direct: Bool, deadline: Date) async -> Verdict {
        let text = String(decoding: playlist.body, as: UTF8.self)
        guard let segment = firstSegmentURL(in: text, base: playlist.url) else {
            // 空列表/纯注释：判死。
            return .fail("playlist-no-segments")
        }
        guard Date() < deadline else { return Verdict(playable: true, verified: true) }
        let session = makeSession(direct: direct, timeout: min(4, max(1, deadline.timeIntervalSinceNow)))
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: segment, cachePolicy: .reloadIgnoringLocalCacheData)
        applyHeaders(headers, to: &request)
        request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return Verdict(playable: true, verified: false) }
            // 200/206 都算通过；403/401/404/410/5xx 判死；其余不判死。
            if (200...299).contains(http.statusCode) {
                var count = 0
                for try await _ in bytes { count += 1; if count >= 512 { break } }
                return Verdict(playable: true, verified: count > 0)
            }
            if [401, 403, 404, 410].contains(http.statusCode) || http.statusCode >= 500 {
                return .fail("segment-http-\(http.statusCode)")
            }
            return Verdict(playable: true, verified: false)
        } catch {
            return Verdict(playable: true, verified: false)
        }
    }

    // MARK: - 直链（mp4 等）

    private static func checkDirect(url: URL, headers: [String: String], deadline: Date) async -> Verdict {
        let proxyConfigured = AnimeNetworkRouting.isSystemProxyConfigured()
        let routes = AnimeNetworkRouting.attemptOrder(for: url)
        var lastFailureReason: String?

        for (index, useDirect) in routes.enumerated() {
            guard Date() < deadline else { break }
            let remaining = deadline.timeIntervalSinceNow
            let routeBudget = index + 1 < routes.count ? min(4.5, max(1.5, remaining * 0.55)) : remaining
            let routeDeadline = Date().addingTimeInterval(routeBudget)

            let result = await probeRange(url: url, headers: headers, direct: useDirect, deadline: routeDeadline)
            switch result {
            case .success(let fetched):
                if looksLikeHTML(fetched.body) {
                    lastFailureReason = "direct-html-body"
                    continue
                }
                var verdict = Verdict(playable: true, verified: !fetched.body.isEmpty)
                verdict.resolvedURL = fetched.url
                if useDirect {
                    AnimeNetworkRouting.markHostDirectOK(url.host)
                    if proxyConfigured {
                        verdict.needsDirectRelay = true
                        logger.notice("preflight_direct_relay host=\(url.host ?? "?", privacy: .public) mode=direct-mp4")
                    }
                } else if index > 0 && routes.first == true {
                    AnimeNetworkRouting.markHostPrefersProxy(url.host)
                    logger.notice("preflight_fallback_proxy host=\(url.host ?? "?", privacy: .public) mode=mp4")
                }
                return verdict
            case .failure(let error):
                if case FetchError.http(let code) = error {
                    lastFailureReason = "direct-http-\(code)"
                } else {
                    lastFailureReason = nil
                }
            }
        }

        if let reason = lastFailureReason,
           reason == "direct-html-body" || reason.contains("-401") || reason.contains("-403")
            || reason.contains("-404") || reason.contains("-410") || reason.contains("-5") {
            return .fail(reason)
        }
        return .pass
    }

    private static func probeRange(url: URL, headers: [String: String], direct: Bool,
                                   deadline: Date) async -> Result<FetchResult, FetchError> {
        let session = makeSession(direct: direct, timeout: min(5, max(1, deadline.timeIntervalSinceNow)))
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        applyHeaders(headers, to: &request)
        request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.notHTTP) }
            guard (200...299).contains(http.statusCode) else { return .failure(.http(http.statusCode)) }
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 65536 { break }
            }
            return .success(FetchResult(body: body, status: http.statusCode,
                                        url: http.url ?? url, mime: http.mimeType ?? ""))
        } catch {
            return .failure(.transport(error))
        }
    }

    // MARK: - 播放列表获取与解析

    private static func fetchPlaylist(url: URL, headers: [String: String], direct: Bool,
                                      deadline: Date) async -> Result<FetchResult, FetchError> {
        let session = makeSession(direct: direct, timeout: min(5, max(1, deadline.timeIntervalSinceNow)))
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        applyHeaders(headers, to: &request)
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.notHTTP) }
            guard (200...299).contains(http.statusCode) else { return .failure(.http(http.statusCode)) }
            guard response.expectedContentLength <= 2 * 1024 * 1024 else { return .failure(.tooLarge) }
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count > 2 * 1024 * 1024 { return .failure(.tooLarge) }
            }
            return .success(FetchResult(body: body, status: http.statusCode,
                                        url: http.url ?? url, mime: http.mimeType ?? ""))
        } catch {
            return .failure(.transport(error))
        }
    }

    static func isPlaylist(_ body: Data) -> Bool {
        String(decoding: body.prefix(256), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .hasPrefix("#EXTM3U")
    }

    static func looksLikeHTML(_ body: Data) -> Bool {
        let head = String(decoding: body.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return head.hasPrefix("<!doctype html") || head.hasPrefix("<html") || head.hasPrefix("<?xml")
    }

    /// master playlist 里 BANDWIDTH 最高的 variant URL（相对路径按 base 展开）。
    static func bestVariantURL(in text: String, base: URL) -> URL? {
        var best: (bandwidth: Int, url: URL)?
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        for (index, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            guard index + 1 < lines.count else { continue }
            let next = lines[index + 1]
            guard !next.isEmpty, !next.hasPrefix("#"),
                  let url = URL(string: next, relativeTo: base)?.absoluteURL,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            let bandwidth = line.range(of: #"BANDWIDTH=(\d+)"#, options: .regularExpression)
                .flatMap { Int(line[$0].dropFirst("BANDWIDTH=".count)) } ?? 0
            if best == nil || bandwidth > best!.bandwidth { best = (bandwidth, url) }
        }
        return best?.url
    }

    /// media playlist 的首个分片 URL（跳过注释与空行；嵌套 m3u8 也返回，由调用方决定）。
    static func firstSegmentURL(in text: String, base: URL) -> URL? {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let url = URL(string: line, relativeTo: base)?.absoluteURL,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            return url
        }
        return nil
    }

    // MARK: - 会话与请求头

    private static func makeSession(direct: Bool, timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        if direct { config.connectionProxyDictionary = [:] }
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2
        return URLSession(configuration: config)
    }

    private static func applyHeaders(_ headers: [String: String], to request: inout URLRequest) {
        for (name, value) in headers {
            // Range/Host/Content-Length 由探测自己控制。
            if ["range", "host", "content-length"].contains(name.lowercased()) { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
    }
}
