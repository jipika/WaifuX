import Foundation
import WebKit
import AppKit

/// 主程序 `WaifuX` 与后台下载进程 `WaifuXHelper` 之间同步 VSThemes 会话 Cookie 的传输结构。
struct VSThemesSyncedCookie: Codable, Sendable {
    let domain: String
    let name: String
    let path: String
    let value: String
    let isSecure: Bool
    let expiresDate: Date?
}

/// VSThemes 页面加载与下载取链（方案 B′，调研 v2 §8 实测结论的工程化）。
///
/// 关键约束（实测）：
/// - 站盾绑 TLS/HTTP2 指纹：过盾 cookie 不可移植到 URLSession ⇒ HTML 链路全程 WKWebView；
/// - 本机 WKWebView（真实 WebKit + 住宅 IP）可自动过盾；盾的「人类检查」不校验 isTrusted，
///   注入合成 mousemove/scroll 即满足；
/// - 下载：合成 click `[data-download]` → 站点 handler 开 popup（`index.php?do=download&hash=…`）
///   → 该页校 Referer 后 HTTP 层重定向到 S3/镜像签名直链（会话无关）；
///   hash 一次性，失败须回详情页重 click；
/// - 不可见/未挂窗 webView 发起的 WKDownload 会 0 字节瞬取消 ⇒ 只用
///   `WKDownload.originalRequest` 取请求，实际下载交 URLSession（Service 层）。
@MainActor
final class VSThemesWebFetcher: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let shared = VSThemesWebFetcher()

    enum FetchError: Error, LocalizedError {
        case challengeBlocked
        case pageTimeout
        case downloadPageError
        case downloadServerError(String)
        case noDownloadButton
        case nsfwLocked
        case invalidSignedURL
        case tooManyRequests

        var errorDescription: String? {
            switch self {
            case .challengeBlocked: return LocalizationService.shared.t("VSThemes 网站验证未通过，请在弹出窗口完成一次验证后重试")
            case .pageTimeout: return LocalizationService.shared.t("VSThemes 页面加载超时")
            case .downloadPageError: return LocalizationService.shared.t("VSThemes 下载页校验失败（Referer/hash），已重试仍失败")
            case .downloadServerError(let reason): return "\(LocalizationService.shared.t("VSThemes 下载失败"))：\(reason)"
            case .noDownloadButton: return LocalizationService.shared.t("VSThemes 详情页未找到下载按钮")
            case .nsfwLocked: return LocalizationService.shared.t("VSThemes 未开启 NSFW，请先登录站点并在设置中关闭 NSFW 限制后下载")
            case .invalidSignedURL: return LocalizationService.shared.t("VSThemes 签名直链校验失败")
            case .tooManyRequests: return LocalizationService.shared.t("页面加载请求过多，请稍后重试")
            }
        }
    }

    private enum DownloadCaptureStrategy {
        case nativeClick
        case directReferer(useAlternateNode: Bool)
    }

    private enum DownloadAttemptFailure: Error {
        case challengeRequired
        case referrerOrHashError(String)
        case serverHTMLError(String)
        case manualVerificationPage(URL)
    }

    // MARK: 串行队列

    private var requestTail: Task<Void, Never>?
    private var queuedRequests = 0
    private var isTerminating = false

    // MARK: 页面加载状态

    /// 当前正在执行导航加载的 WKWebView（供 `didFinish` 匹配当前请求）。
    private var webView: WKWebView?
    private var pageReply: CheckedContinuation<String, Error>?
    private var pageTimeout: Task<Void, Never>?
    private var pageID: UUID?
    /// PoW 壳页自动 reload 次数（每次 loadPage 重置）。
    private var powReloads = 0
    private var powReloadTask: Task<Void, Never>?

    // MARK: 常驻后台抓取会话（复用已过盾 WKWebView + 内容拦截规则）

    private var bgContentRuleList: WKContentRuleList?
    private var didAttemptRuleListCompile = false
    /// PC 端常驻后台抓取窗与 WebView（列表/搜索/详情/排序复用，支持同源 fetch 快路径）。
    private var bgWebView: WKWebView?
    private var bgWindow: NSWindow?
    /// 移动端常驻后台抓取窗与 WebView（翻页时直接继续往下滚一页，不再从第 1 页重滚）。
    private var mobileWebView: WKWebView?
    private var mobileWindow: NSWindow?
    private var mobileLoadedURL: URL?
    private var mobileCurrentPage = 0
    /// 后台常驻抓取 WebView 空闲回收计时器（3 分钟无请求自动释放 WebContent 进程内存）。
    private var persistentIdleCleanupTask: Task<Void, Never>?
    private static let persistentIdleTTLSeconds: UInt64 = 180

    /// 后台抓取内容拦截规则：拦截图片、视频、字体及常见第三方统计/广告脚本，保留主站 HTML、CSS、过盾脚本与 Cloudflare 验证资源。
    /// 注意：WebKit Content Blocker 正则不支持 `|` 析取，因此统计/广告域拆分独立规则，末尾以 `ignore-previous-rules` 放行 Cloudflare。
    nonisolated static let backgroundContentRuleListJSON = """
    [
      {
        "trigger": {
          "url-filter": ".*",
          "resource-type": ["image", "media", "font"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*mc\\\\.yandex\\\\.ru/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*an\\\\.yandex\\\\.ru/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*yandex\\\\.ru/ads/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*adfox\\\\.ru/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*googletagmanager\\\\.com/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*google-analytics\\\\.com/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*googlesyndication\\\\.com/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*doubleclick\\\\.net/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*clarity\\\\.ms/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*connect\\\\.facebook\\\\.net/", "resource-type": ["script", "raw", "fetch", "ping"] },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://[^/]*cloudflare\\\\.com/" },
        "action": { "type": "ignore-previous-rules" }
      }
    ]
    """

    // MARK: 取链状态

    private var downloadChild: WKWebView?
    private var childWindow: NSWindow?
    private var manualDownloadWindow: NSWindow?
    private var manualDownloadWebView: WKWebView?
    private var signedURLReply: CheckedContinuation<URLRequest, Error>?
    private var captureTimeout: Task<Void, Never>?
    private var downloadPoWReloads = 0
    private var downloadPoWReloadTask: Task<Void, Never>?
    private var isAwaitingDirectDownload = false
    private var lastDownloadHTTPStatus: Int?
    private var lastDownloadDetailURL: URL?
    private var lastDownloadNode = 1
    private var lastDownloadUserID = 0
    private var loginWindow: NSWindow?
    private var loginWebView: WKWebView?
    private var manualWindow: NSWindow?
    private var manualWebView: WKWebView?
    private var manualReply: CheckedContinuation<Void, Error>?

    /// 签名直链允许的 host（S3 + 站点镜像）。
    static let signedHostSuffixes = ["regru.cloud", "clo.ru", "beget.cloud", "beget.tech", "adman.com", "vsthemes.org"]

    private override init() { super.init() }

    // MARK: - 公开 API

    func fetchHTML(from url: URL) async throws -> String {
        try await enqueue { try await self.loadPage(url) }
    }

    /// 加载移动端列表页并支持增量滚动翻页：
    /// 复用常驻移动端 `WKWebView`（挂内容拦截规则屏蔽图片/视频/字体），
    /// 同 URL 续翻下一页时直接在其上增量往下滚一页，不再销毁重建并从第 1 页重滚。
    func fetchMobilePage(from url: URL, page: Int) async throws -> (html: String, batches: [String]) {
        try await enqueue { try await self.loadMobileScrolledPage(url, targetPage: max(1, page)) }
    }

    private func loadMobileScrolledPage(_ url: URL, targetPage: Int) async throws -> (html: String, batches: [String]) {
        persistentIdleCleanupTask?.cancel()
        defer { schedulePersistentIdleCleanup() }

        let canReuseExisting: Bool = {
            guard targetPage > 1,
                  let existing = mobileWebView,
                  mobileLoadedURL == url,
                  mobileCurrentPage > 0,
                  targetPage > mobileCurrentPage,
                  let currentURL = existing.url,
                  currentURL.host?.lowercased() == url.host?.lowercased() else {
                return false
            }
            return true
        }()

        let view: WKWebView
        var html = ""
        let scrollsNeeded: Int

        if canReuseExisting, let existing = mobileWebView {
            view = existing
            scrollsNeeded = max(1, min(targetPage - mobileCurrentPage, 4))
        } else {
            let ruleList = await ensureBackgroundContentRuleList()
            view = ensurePersistentMobileWebView(ruleList: ruleList)
            mobileLoadedURL = nil
            mobileCurrentPage = 0
            webView = view
            let id = UUID()
            pageID = id
            powReloads = 0
            armPageTimeout(id, seconds: 90)
            defer {
                pageTimeout?.cancel(); pageTimeout = nil
                powReloadTask?.cancel(); powReloadTask = nil
                if webView === view { webView = nil }
                pageID = nil
                pageReply = nil
            }
            do {
                html = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (reply: CheckedContinuation<String, Error>) in
                        pageReply = reply
                        view.load(URLRequest(url: url))
                    }
                } onCancel: { [weak self] in
                    Task { @MainActor in self?.failPage(id, error: CancellationError()) }
                }
                if VSThemesParser.isChallengePage(html: html) {
                    try await presentManualVerification(url: url)
                    html = try await reloadPageInView(view, url: url, id: id, seconds: 45)
                    guard !VSThemesParser.isChallengePage(html: html) else { throw FetchError.challengeBlocked }
                }
                if VSThemesParser.didRedirectAwayToHome(requested: url, landed: view.url) {
                    html = try await reloadPageInView(view, url: url, id: id, seconds: 45)
                }
            } catch {
                teardownPersistentMobileWebView()
                throw error
            }
            mobileLoadedURL = url
            mobileCurrentPage = 1
            scrollsNeeded = targetPage > 1 ? max(1, min(targetPage - 1, 12)) : 0
        }

        if scrollsNeeded > 0 {
            var progressedSteps = 0
            for _ in 0..<scrollsNeeded {
                try Task.checkCancellation()
                let prevCount = (try? await view.evaluateJavaScript("document.querySelectorAll('figure.verticalItem').length")) as? Int ?? 0
                let prevBatches = (try? await view.evaluateJavaScript("(window.__wxMobileBatches || []).length")) as? Int ?? 0
                _ = try? await view.evaluateJavaScript("""
                (() => {
                  const h = Math.max(document.body.scrollHeight, document.documentElement.scrollHeight);
                  window.scrollTo(0, h);
                  window.dispatchEvent(new Event('scroll'));
                  document.dispatchEvent(new Event('scroll'));
                })()
                """)
                var grew = false
                for _ in 0..<14 {
                    try await Task.sleep(nanoseconds: 350_000_000)
                    let curCount = (try? await view.evaluateJavaScript("document.querySelectorAll('figure.verticalItem').length")) as? Int ?? 0
                    let curBatches = (try? await view.evaluateJavaScript("(window.__wxMobileBatches || []).length")) as? Int ?? 0
                    if curCount > prevCount || curBatches > prevBatches {
                        grew = true
                        break
                    }
                }
                if grew {
                    progressedSteps += 1
                } else {
                    break
                }
            }
            mobileCurrentPage += progressedSteps
        }

        let finalHTML = (try? await view.evaluateJavaScript("document.documentElement.outerHTML")) as? String ?? html
        let batches = (try? await view.evaluateJavaScript("window.__wxMobileBatches || []")) as? [String] ?? []
        return (finalHTML, batches)
    }

    /// 切换站点排序：在列表页提交 DLE news_set_sort 表单（POST 后站点记会话排序），
    /// 返回提交后的列表 HTML 供调用方直接解析。
    func applySort(field: String, on listURL: URL) async throws -> String {
        try await enqueue { try await self.submitSort(field: field, on: listURL) }
    }

    private func submitSort(field: String, on listURL: URL) async throws -> String {
        persistentIdleCleanupTask?.cancel()
        defer { schedulePersistentIdleCleanup() }
        await ensureAdultCookieIfNeeded()

        let ruleList = await ensureBackgroundContentRuleList()
        let view = ensurePersistentBGWebView(ruleList: ruleList)
        webView = view
        let id = UUID()
        pageID = id
        powReloads = 0
        armPageTimeout(id, seconds: 90)
        defer {
            pageTimeout?.cancel(); pageTimeout = nil
            powReloadTask?.cancel(); powReloadTask = nil
            if webView === view { webView = nil }
            pageID = nil
            pageReply = nil
        }
        var html: String
        do {
            html = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (reply: CheckedContinuation<String, Error>) in
                    self.pageReply = reply
                    view.load(URLRequest(url: listURL))
                }
            } onCancel: { [weak self] in
                Task { @MainActor in self?.failPage(id, error: CancellationError()) }
            }
            if VSThemesParser.isChallengePage(html: html) {
                try await presentManualVerification(url: listURL)
                html = try await reloadPageInView(view, url: listURL, id: id, seconds: 60)
                guard !VSThemesParser.isChallengePage(html: html) else { throw FetchError.challengeBlocked }
            }
            // 首次过盾/PoW 后站点可能重定向到根首页（/en/）：自动纠偏重加载目标分类页一次。
            if VSThemesParser.didRedirectAwayToHome(requested: listURL, landed: view.url) {
                html = try await reloadPageInView(view, url: listURL, id: id, seconds: 60)
            }
        } catch {
            teardownPersistentBGWebView()
            throw error
        }
        // 已是目标排序则直接返回，避免每次首屏都多一次 POST+重载（站点有风控预算）。
        let probe = """
        JSON.stringify({
          cur: document.querySelector('#dlenewssortby')?.value || '',
          sn: document.querySelector('#set_new_sort')?.value || '',
          sd: document.querySelector('#set_direction_sort')?.value || '',
          form: !!document.querySelector('#news_set_sort')
        })
        """
        guard let raw = (try? await view.evaluateJavaScript(probe)) as? String,
              let data = raw.data(using: .utf8),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return html
        }
        let current = (info["cur"] as? String ?? "").lowercased()
        guard (info["form"] as? Bool) == true, current != field.lowercased() else { return html }
        let sn = info["sn"] as? String ?? ""
        let sd = info["sd"] as? String ?? ""
        // 同步 XHR：evaluateJavaScript 不 await Promise，async IIFE 会返回 nil。
        let script = """
        (() => {
          const body = new URLSearchParams({ dlenewssortby: '\(field)', dledirection: 'desc', set_new_sort: '\(sn)', set_direction_sort: '\(sd)' }).toString();
          const x = new XMLHttpRequest();
          x.open('POST', window.location.href, false);
          x.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded; charset=UTF-8');
          x.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
          try { x.send(body); } catch (e) { return 'sendfail:' + e; }
          const t = (x.responseText || '').trim();
          return t === 'OK' ? 'OK' : 'fail:' + x.status + ':' + t.slice(0, 40);
        })()
        """
        let result = (try? await view.evaluateJavaScript(script)) as? String ?? "nil"
        guard result == "OK" else {
            print("[VSThemesWebFetcher] 排序提交未确认: \(result)")
            return html
        }
        // 排序记在会话上：重载同一 URL 取新顺序。
        return try await reloadPageInView(view, url: listURL, id: id, seconds: 90)
    }

    private func reloadPageInView(_ view: WKWebView, url: URL, id: UUID, seconds: TimeInterval) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<String, Error>) in
                self.pageReply = reply
                self.pageID = id
                self.powReloads = 0
                self.armPageTimeout(id, seconds: seconds)
                view.load(URLRequest(url: url))
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.failPage(id, error: CancellationError()) }
        }
    }

    /// 详情页 → 合成 click / 显式 Referer / 镜像切换 → originalRequest → 签名直链 URLRequest。
    func resolveDownloadURL(detailURL: URL) async throws -> URLRequest {
        try await enqueue { try await self.captureSignedURL(detailURL: detailURL) }
    }

    func prepareForProcessTermination() {
        isTerminating = true
        persistentIdleCleanupTask?.cancel()
        persistentIdleCleanupTask = nil
        teardownPersistentBGWebView()
        teardownPersistentMobileWebView()
        loginWindow?.orderOut(nil)
        authWindow?.orderOut(nil)
        manualWindow?.orderOut(nil)
        manualDownloadWindow?.orderOut(nil)
        pageWindow?.orderOut(nil)
        childWindow?.orderOut(nil)
        removeAllCloseObservers()
        requestTail?.cancel()
        if let id = pageID { failPage(id, error: CancellationError()) }
        signedURLReply?.resume(throwing: CancellationError())
        signedURLReply = nil
    }

    // MARK: - 队列

    private func enqueue<T>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard !isTerminating else { throw CancellationError() }
        guard queuedRequests < 8 else { throw FetchError.tooManyRequests }
        let previous = requestTail
        queuedRequests += 1
        let box = ResultBox<T>()
        let task = Task { @MainActor in
            _ = await previous?.value
            do { box.value = .success(try await operation()) }
            catch { box.value = .failure(error) }
        }
        requestTail = task
        defer {
            queuedRequests -= 1
            if requestTail == task { requestTail = nil }
        }
        return try await withTaskCancellationHandler {
            await task.value
            try Task.checkCancellation()
            return try box.value.get()
        } onCancel: {
            task.cancel()
        }
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var value: Result<T, Error> = .failure(CancellationError())
    }

    // MARK: - 页面加载

    private var pageWindow: NSWindow?

    private func ensureBackgroundContentRuleList() async -> WKContentRuleList? {
        if let existing = bgContentRuleList { return existing }
        guard !didAttemptRuleListCompile else { return nil }
        didAttemptRuleListCompile = true
        let identifier = "com.waifux.vsthemes.bg-scrape.v2"
        do {
            let compiled = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: Self.backgroundContentRuleListJSON
            )
            bgContentRuleList = compiled
            return compiled
        } catch {
            AppLogger.warn(.media, "VSThemes 内容拦截规则编译失败，回退常规加载", metadata: [
                "error": error.localizedDescription
            ])
            return nil
        }
    }

    private func ensurePersistentBGWebView(ruleList: WKContentRuleList?) -> WKWebView {
        if let existing = bgWebView, bgWindow != nil {
            return existing
        }
        teardownPersistentBGWebView()
        let view = makeWebView(
            frame: NSRect(x: 0, y: 0, width: 1280, height: 800),
            contentRuleList: ruleList
        )
        let window = makeWindow(width: 1280, height: 800, x: 140, y: 140)
        window.contentView = view
        window.title = "VSThemes"
        // 后台无感：不抢焦点、视觉不可见（alpha 0 但 isVisible=true，
        // 保持 document.visibilityState=visible 以过 Turnstile/PoW 的可见性检查）。
        window.alphaValue = 0.0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [.stationary, .ignoresCycle]
        window.orderFrontRegardless()
        bgWindow = window
        bgWebView = view
        return view
    }

    private func ensurePersistentMobileWebView(ruleList: WKContentRuleList?) -> WKWebView {
        if let existing = mobileWebView, mobileWindow != nil {
            return existing
        }
        teardownPersistentMobileWebView()
        let view = makeWebView(
            frame: NSRect(x: 0, y: 0, width: 1280, height: 900),
            observeMobileBatches: true,
            contentRuleList: ruleList
        )
        let window = makeWindow(width: 1280, height: 900, x: 140, y: 140)
        window.contentView = view
        window.title = "VSThemes Mobile"
        window.alphaValue = 0.0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [.stationary, .ignoresCycle]
        window.orderFrontRegardless()
        mobileWindow = window
        mobileWebView = view
        return view
    }

    private func teardownPersistentBGWebView() {
        if let view = bgWebView {
            if webView === view { webView = nil }
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
        }
        bgWebView = nil
        if let window = bgWindow {
            window.orderOut(nil)
            removeCloseObserver(for: window)
        }
        bgWindow = nil
    }

    private func teardownPersistentMobileWebView() {
        if let view = mobileWebView {
            if webView === view { webView = nil }
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
        }
        mobileWebView = nil
        if let window = mobileWindow {
            window.orderOut(nil)
            removeCloseObserver(for: window)
        }
        mobileWindow = nil
        mobileLoadedURL = nil
        mobileCurrentPage = 0
    }

    private func schedulePersistentIdleCleanup() {
        persistentIdleCleanupTask?.cancel()
        guard !isTerminating else { return }
        persistentIdleCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.persistentIdleTTLSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.queuedRequests == 0, self.pageReply == nil else { return }
            self.teardownPersistentBGWebView()
            self.teardownPersistentMobileWebView()
        }
    }

    /// 同源纯 HTML 快路径：在已过盾常驻 `bgWebView` 内走 `fetch()` 取文本，
    /// 跳过整页 DOM 构建、样式布局与脚本执行；遇到盾页、PoW、非 200 或重定向偏航时返回 nil 交回整页加载。
    private func trySameOriginFetchHTML(from url: URL, in view: WKWebView) async -> String? {
        guard siteVerified,
              let currentURL = view.url,
              currentURL.scheme?.lowercased() == url.scheme?.lowercased(),
              currentURL.host?.lowercased() == url.host?.lowercased() else {
            return nil
        }
        let script = """
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 15000);
        try {
          const resp = await fetch(targetURL, {
            method: 'GET',
            credentials: 'include',
            redirect: 'follow',
            signal: controller.signal,
            headers: { 'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' }
          });
          const html = await resp.text();
          return JSON.stringify({ ok: resp.ok, status: resp.status, url: resp.url || '', html });
        } catch (e) {
          return JSON.stringify({ ok: false, status: 0, url: '', html: '' });
        } finally {
          clearTimeout(timer);
        }
        """
        guard let raw = (try? await view.callAsyncJavaScript(
            script,
            arguments: ["targetURL": url.absoluteString],
            in: nil,
            contentWorld: .page
        )) as? String,
              let data = raw.data(using: .utf8),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (info["ok"] as? Bool) == true,
              (info["status"] as? Int) == 200,
              let html = info["html"] as? String,
              html.count > 1024 else {
            return nil
        }
        guard !VSThemesParser.isChallengePage(html: html),
              !VSThemesParser.isPoWShellPage(html: html) else {
            return nil
        }
        let landedURL = (info["url"] as? String).flatMap(URL.init(string:))
        guard !VSThemesParser.didRedirectAwayToHome(requested: url, landed: landedURL) else {
            return nil
        }
        // 已登录会话若在 fetch 响应里意外掉回游客态，交回整页加载刷新会话。
        if siteLoggedIn, !VSThemesParser.isLoggedIn(html: html) {
            return nil
        }
        siteVerified = true
        siteLoggedIn = VSThemesParser.isLoggedIn(html: html)
        if let name = VSThemesParser.parseUsername(html: html) {
            siteUsername = name
        } else if !siteLoggedIn {
            siteUsername = nil
        }
        return html
    }

    private func loadPage(_ url: URL) async throws -> String {
        persistentIdleCleanupTask?.cancel()
        defer { schedulePersistentIdleCleanup() }
        await ensureAdultCookieIfNeeded()

        // 快路径：已过盾常驻 bgWebView 内同源 fetch 取纯 HTML，零新建窗口、零页面渲染。
        if let existing = bgWebView,
           let fastHTML = await trySameOriginFetchHTML(from: url, in: existing) {
            return fastHTML
        }

        let ruleList = await ensureBackgroundContentRuleList()
        let view = ensurePersistentBGWebView(ruleList: ruleList)
        webView = view
        let id = UUID()
        pageID = id
        powReloads = 0
        armPageTimeout(id, seconds: 90)
        defer {
            pageTimeout?.cancel(); pageTimeout = nil
            powReloadTask?.cancel(); powReloadTask = nil
            if webView === view { webView = nil }
            pageID = nil
            pageReply = nil
        }
        do {
            var html = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (reply: CheckedContinuation<String, Error>) in
                    pageReply = reply
                    view.load(URLRequest(url: url))
                }
            } onCancel: { [weak self] in
                Task { @MainActor in self?.failPage(id, error: CancellationError()) }
            }
            if VSThemesParser.isChallengePage(html: html) {
                // 自动过盾失败 → 可见窗口人工一次 → 重试原 URL。
                try await presentManualVerification(url: url)
                html = try await reloadPageInView(view, url: url, id: id, seconds: 45)
                guard !VSThemesParser.isChallengePage(html: html) else { throw FetchError.challengeBlocked }
            }
            // 首次过盾/PoW 后站点可能重定向到根首页（/en/）：此时盾会话已就绪，自动纠偏一次直达目标页。
            if VSThemesParser.didRedirectAwayToHome(requested: url, landed: view.url) {
                html = try await reloadPageInView(view, url: url, id: id, seconds: 45)
            }
            return html
        } catch {
            teardownPersistentBGWebView()
            throw error
        }
    }

    /// 统一窗口工厂。
    ///
    /// ⚠️ 程序化创建的 `NSWindow` 默认 `isReleasedWhenClosed = true`：用户点关闭时
    /// AppKit 会额外 release 一次，而 Swift ARC 仍持有强引用 → 悬垂指针，
    /// 下一次访问（如轮询 `window.isVisible`）直接 EXC_BAD_ACCESS（2026-12-08 实测崩溃）。
    /// 因此所有窗口必须交由 ARC 管理生命周期，关闭只 orderOut，由关闭回调驱动状态收敛。
    private func registerUserFacingWindow(_ window: NSWindow) {
        #if !WAIFUX_HELPER
        WindowSpaceCoordinator.register(window, role: .utilitySecondary)
        #else
        window.collectionBehavior.insert(.moveToActiveSpace)
        #endif
    }

    private func showUserFacingWindow(_ window: NSWindow) {
        #if !WAIFUX_HELPER
        WindowSpaceCoordinator.show(window, role: .utilitySecondary)
        #else
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        #endif
    }

    private func unregisterUserFacingWindow(_ window: NSWindow) {
        #if !WAIFUX_HELPER
        WindowSpaceCoordinator.unregister(window)
        #endif
    }

    private func notifyUserFacingWindowClosed(_ window: NSWindow) {
        #if !WAIFUX_HELPER
        AppDelegate.shared?.handleAuxiliaryWindowDidClose(window)
        #endif
    }

    private func notifyUserFacingWindowChanged() {
        #if !WAIFUX_HELPER
        AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
        #endif
    }

    private func makeWindow(width: CGFloat, height: CGFloat, x: CGFloat, y: CGFloat,
                            resizable: Bool = false,
                            isUserFacing: Bool = false,
                            onClose: (@MainActor @Sendable () -> Void)? = nil) -> NSWindow {
        var style: NSWindow.StyleMask = [.titled, .closable]
        if resizable { style.insert(.resizable) }
        if isUserFacing { style.insert(.miniaturizable) }
        let window = NSWindow(contentRect: NSRect(x: x, y: y, width: width, height: height),
                              styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if isUserFacing {
            window.tabbingMode = .disallowed
            registerUserFacingWindow(window)
        } else {
            window.isExcludedFromWindowsMenu = true
        }
        if let onClose {
            let token = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    onClose()
                    if isUserFacing, let closedWindow = window {
                        self?.notifyUserFacingWindowClosed(closedWindow)
                    }
                }
            }
            windowCloseObservers[ObjectIdentifier(window)] = token
        }
        return window
    }

    /// 窗口关闭观察者：按窗口精确摘除。
    /// 登录窗与人工验证窗可能并存，不能一把清掉别人的观察者。
    private var windowCloseObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    private func removeCloseObserver(for window: NSWindow) {
        if let token = windowCloseObservers.removeValue(forKey: ObjectIdentifier(window)) {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func removeAllCloseObservers() {
        for token in windowCloseObservers.values {
            NotificationCenter.default.removeObserver(token)
        }
        windowCloseObservers.removeAll()
    }

    /// 判定脚本：取 userid 与 username，避免每秒序列化整页 HTML。
    private static let loginStateScript = """
    (() => {
      const h = document.documentElement.innerHTML;
      const m = h.match(/userid\\s*=\\s*(\\d+)/);
      const u = h.match(/username\\s*=\\s*['"]([^'"]*)['"]/);
      return JSON.stringify({ id: m ? m[1] : '', username: u ? u[1] : '' });
    })()
    """

    private func makeWebView(
        frame: NSRect,
        observeMobileBatches: Bool = false,
        contentRuleList: WKContentRuleList? = nil
    ) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        if let contentRuleList {
            configuration.userContentController.add(contentRuleList)
        }
        let allowAdultConfirm = VSThemesService.showNSFWEnabled ? "true" : "false"
        let batchObserver = observeMobileBatches ? """
        window.__wxMobileBatches = [];
        (() => {
          const pushText = (t) => {
            if (typeof t === 'string' && t.includes('"altvideo"') && t.includes('"photo"')) {
              window.__wxMobileBatches.push(t);
            }
          };
          const origFetch = window.fetch;
          if (typeof origFetch === 'function') {
            window.fetch = function(...args) {
              return origFetch.apply(this, args).then(resp => {
                try { resp.clone().text().then(pushText).catch(() => {}); } catch {}
                return resp;
              });
            };
          }
          const origSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.send = function(...args) {
            this.addEventListener('load', function() {
              try { pushText(this.responseText); } catch {}
            });
            return origSend.apply(this, args);
          };
        })();
        """ : ""
        let js = """
        \(batchObserver)
        try {
          if (\(allowAdultConfirm) && !document.cookie.includes('confirmAdult=')) {
            document.cookie = 'confirmAdult=1; path=/; max-age=86400';
          }
        } catch {}
        window.addEventListener('DOMContentLoaded', () => {
          window.dispatchEvent(new MouseEvent('mousemove', {bubbles: true}));
          window.dispatchEvent(new Event('scroll'));
        });
        """
        configuration.userContentController.addUserScript(
            WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: frame, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        return view
    }

    /// 站点是否已放行（最近一次页面非质询/非 PoW 壳）。NSFW 开关仅在此后显示。
    private(set) var siteVerified = false
    /// 最近一次页面解析出的登录态（userid != 0）。
    private(set) var siteLoggedIn = false
    /// 最近一次页面解析出的用户名（用于打开 `/en/user/{username}/#nsfw`）。
    private(set) var siteUsername: String?

    /// 可见登录窗：站点只有 OAuth/PIN，必须由用户自己完成；App 不采集凭据，
    /// 只复用 WKWebView 会话 cookie。返回登录是否成功。
    func presentSiteLogin() async -> Bool {
        // 同一时刻只允许一个登录窗，避免重复点击叠窗。
        guard loginWindow == nil else { return siteLoggedIn }
        let view = makeWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768))
        let box = LoginBox()
        let window = makeWindow(width: 1024, height: 768, x: 200, y: 200, resizable: true, isUserFacing: true) {
            box.closed = true
        }
        window.contentView = view
        window.title = LocalizationService.shared.t("vsthemes.login.title")
        window.center()
        loginWindow = window
        loginWebView = view
        showUserFacingWindow(window)
        defer {
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            window.orderOut(nil)
            unregisterUserFacingWindow(window)
            removeCloseObserver(for: window)
            loginWindow = nil
            loginWebView = nil
            authWindow?.close()
            authPopupClosed()
            notifyUserFacingWindowChanged()
        }
        view.load(URLRequest(url: URL(string: VSThemesParser.siteOrigin + "/en/login.html")!))
        // 站点硬门：未勾「个人数据处理同意」时 OAuth 点击被 preventDefault（点了没反应）。
        // 不代用户勾选（涉及个人数据同意，必须由用户自己确认），只在窗内提示。
        Task { @MainActor [weak view] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let view else { return }
            _ = try? await view.evaluateJavaScript("""
            (() => {
              const box = document.querySelector('input[name="personaldata"]');
              if (!box || box.checked || document.getElementById('wx-consent-hint')) return 'skip';
              const label = box.closest('label') || box.parentElement;
              if (!label) return 'nolabel';
              const hint = document.createElement('div');
              hint.id = 'wx-consent-hint';
              hint.textContent = '⚠️ 请先勾选上方同意框，否则登录按钮不会响应';
              hint.style.cssText = 'margin-top:8px;padding:8px 10px;border-radius:8px;font-size:12px;font-weight:600;color:#fff;background:rgba(255,149,0,.92)';
              label.insertAdjacentElement('afterend', hint);
              box.addEventListener('change', () => hint.remove(), { once: true });
              return 'hinted';
            })()
            """)
        }
        // 轮询登录态：用户完成 OAuth 后 userid 变为非 0（最长 5 分钟）。
        // 关窗即结束（box.closed 由 willClose 回调置位，不读可能已释放的 window）。
        for _ in 0..<300 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if box.closed || Task.isCancelled { break }
            let raw = (try? await view.evaluateJavaScript(Self.loginStateScript)) as? String ?? ""
            if let data = raw.data(using: .utf8),
               let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let idStr = info["id"] as? String,
               let id = Int(idStr), id != 0 {
                // OAuth 回跳后再确认一次，避免中间页误判。
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                siteLoggedIn = true
                siteVerified = true
                if let name = info["username"] as? String, !name.isEmpty {
                    siteUsername = name
                }
                // 授权已成功：关掉第三方授权窗，回到主登录窗收敛，并重置后台常驻会话以同步新登录态。
                teardownPersistentBGWebView()
                teardownPersistentMobileWebView()
                authWindow?.close()
                authPopupClosed()
                return true
            }
        }
        return siteLoggedIn
    }

    /// 打开可见站点设置页（直达 `/en/user/{username}/#nsfw`），让用户自行勾选开启 18+ 成人内容并保存；
    /// 窗口关闭后返回，由上层自动刷新列表。
    func presentSiteAdultSettings() async {
        guard loginWindow == nil else { return }
        let targetURL: URL
        if let name = siteUsername?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), !name.isEmpty {
            targetURL = URL(string: "\(VSThemesParser.siteOrigin)/en/user/\(name)/#nsfw")
                ?? URL(string: VSThemesParser.siteOrigin + "/en/")!
        } else {
            targetURL = URL(string: VSThemesParser.siteOrigin + "/en/")!
        }
        let view = makeWebView(frame: NSRect(x: 0, y: 0, width: 1080, height: 780))
        let box = LoginBox()
        let window = makeWindow(width: 1080, height: 780, x: 180, y: 180, resizable: true, isUserFacing: true) {
            box.closed = true
        }
        window.contentView = view
        window.title = LocalizationService.shared.t("vsthemes.accountSettings.title")
        window.center()
        loginWindow = window
        loginWebView = view
        showUserFacingWindow(window)
        defer {
            teardownPersistentBGWebView()
            teardownPersistentMobileWebView()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            window.orderOut(nil)
            unregisterUserFacingWindow(window)
            removeCloseObserver(for: window)
            loginWindow = nil
            loginWebView = nil
            authWindow?.close()
            authPopupClosed()
            notifyUserFacingWindowChanged()
        }
        view.load(URLRequest(url: targetURL))
        for _ in 0..<300 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if box.closed || Task.isCancelled { break }
            if let raw = (try? await view.evaluateJavaScript(Self.loginStateScript)) as? String,
               let data = raw.data(using: .utf8),
               let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let idStr = info["id"] as? String, let id = Int(idStr) {
                    siteLoggedIn = id != 0
                }
                if let name = info["username"] as? String, !name.isEmpty {
                    siteUsername = name
                }
            }
        }
    }

    /// 登录窗关闭信号（值语义盒子，跨闭包共享，避免捕获 NSWindow 本体）。
    private final class LoginBox: @unchecked Sendable {
        var closed = false
    }

    /// 登出：只清 vsthemes 域的 cookie，不影响其它站点会话。
    func clearSiteSession() async {
        teardownPersistentBGWebView()
        teardownPersistentMobileWebView()
        let store = WKWebsiteDataStore.default()
        let types: Set<String> = [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage]
        let records = await store.dataRecords(ofTypes: types)
        let siteRecords = records.filter { $0.displayName.contains("vsthemes") }
        if !siteRecords.isEmpty {
            await store.removeData(ofTypes: types, for: siteRecords)
        }
        siteLoggedIn = false
        siteUsername = nil
        await syncSessionToBackgroundHelperIfNeeded(replaceExisting: true)
    }

    // MARK: - 跨进程会话同步（主程序 WaifuX → 后台下载进程 WaifuXHelper）

    private static func isVSThemesCookieDomain(_ domain: String) -> Bool {
        let normalized = domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return normalized == "vsthemes.org" || normalized.hasSuffix(".vsthemes.org")
    }

    /// 导出当前进程 `WKWebsiteDataStore.default()` 中的 `vsthemes.org` Cookie（含登录态与过盾票据）。
    func exportVSThemesCookies() async -> [VSThemesSyncedCookie] {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return all.compactMap { cookie in
            guard Self.isVSThemesCookieDomain(cookie.domain) else { return nil }
            return VSThemesSyncedCookie(
                domain: cookie.domain,
                name: cookie.name,
                path: cookie.path.isEmpty ? "/" : cookie.path,
                value: cookie.value,
                isSecure: cookie.isSecure,
                expiresDate: cookie.expiresDate
            )
        }
    }

    /// 后台进程导入主程序同步过来的 `vsthemes.org` Cookie 与 NSFW 选择状态。
    /// 背景：主程序（`com.waifux.app`）与 Helper（`com.waifux.app.helper`）拥有各自独立的
    /// `WKWebsiteDataStore.default()`；不同步时 Helper 始终以游客 `userid=0` 下载，NSFW 会被 498 拦截。
    func importVSThemesCookies(
        _ cookies: [VSThemesSyncedCookie],
        nsfwEnabled: Bool,
        replaceExisting: Bool = false
    ) async {
        VSThemesService.setNSFWSelectionEnabled(nsfwEnabled)
        let cookieStore = WKWebsiteDataStore.default().httpCookieStore

        if replaceExisting {
            let incomingKeys = Set(cookies.map {
                "\($0.domain.lowercased())|\($0.name)|\($0.path)"
            })
            let existing = await cookieStore.allCookies()
            for old in existing where Self.isVSThemesCookieDomain(old.domain) {
                let key = "\(old.domain.lowercased())|\(old.name)|\(old.path)"
                if !incomingKeys.contains(key) {
                    await cookieStore.deleteCookie(old)
                }
            }
        }

        var hasAuthCookie = false
        var hasConfirmAdult = false
        for item in cookies where Self.isVSThemesCookieDomain(item.domain) {
            if item.name == "dle_user_id" && !item.value.isEmpty && item.value != "0" {
                hasAuthCookie = true
            }
            if item.name == "confirmAdult" {
                hasConfirmAdult = true
            }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .domain: item.domain,
                .path: item.path.isEmpty ? "/" : item.path,
                .name: item.name,
                .value: item.value
            ]
            if item.isSecure {
                properties[.secure] = "TRUE"
            }
            if let expires = item.expiresDate {
                properties[.expires] = expires
            }
            if let httpCookie = HTTPCookie(properties: properties) {
                await cookieStore.setCookie(httpCookie)
            }
        }

        if nsfwEnabled && !hasConfirmAdult {
            await ensureAdultCookieIfNeeded()
        }

        siteLoggedIn = hasAuthCookie
        if !hasAuthCookie {
            siteUsername = nil
        }
        teardownPersistentBGWebView()
        teardownPersistentMobileWebView()

        AppLogger.info(.download, "VSThemes 后台会话已同步", metadata: [
            "cookieCount": String(cookies.count),
            "hasAuth": String(hasAuthCookie),
            "nsfwEnabled": String(nsfwEnabled),
            "replaceExisting": String(replaceExisting)
        ])
    }

    /// 主程序将当前 `vsthemes.org` Cookie 与 NSFW 状态同步给 `WaifuXHelper`（下载执行进程）。
    func syncSessionToBackgroundHelperIfNeeded(replaceExisting: Bool = false) async {
        guard BackgroundRuntimeRole.isRemoteUI else { return }
        let cookies = await exportVSThemesCookies()
        guard let encoded = try? JSONEncoder().encode(cookies) else { return }
        do {
            _ = try await BackgroundRuntimeBridge.request("vsthemes.syncSession", [
                "cookies": encoded,
                "nsfwEnabled": VSThemesService.showNSFWEnabled,
                "replaceExisting": replaceExisting
            ])
        } catch {
            AppLogger.warn(.download, "VSThemes 同步会话到后台 Helper 失败", metadata: [
                "error": error.localizedDescription
            ])
        }
    }

    private func armPageTimeout(_ id: UUID, seconds: TimeInterval) {
        pageTimeout?.cancel()
        pageTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.failPage(id, error: FetchError.pageTimeout)
        }
    }

    private func failPage(_ id: UUID, error: Error) {
        guard pageID == id, let reply = pageReply else { return }
        pageReply = nil
        reply.resume(throwing: error)
    }

    // MARK: - 人工过盾回退

    private func presentManualVerification(url: URL) async throws {
        let view = makeWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768))
        let box = LoginBox()
        let window = makeWindow(width: 1024, height: 768, x: 160, y: 160, isUserFacing: true) { box.closed = true }
        window.contentView = view
        window.title = LocalizationService.shared.t("VSThemes 网站验证")
        manualWindow = window
        manualWebView = view
        showUserFacingWindow(window)
        view.load(URLRequest(url: url))
        defer {
            manualWebView = nil
            manualWindow = nil
            window.orderOut(nil)
            unregisterUserFacingWindow(window)
            removeCloseObserver(for: window)
            view.navigationDelegate = nil
            view.uiDelegate = nil
            notifyUserFacingWindowChanged()
        }
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            manualReply = reply
            // 轮询盾是否消失（人工完成 Turnstile 后页面自动跳转）。
            Task { @MainActor [weak self] in
                for _ in 0..<120 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self, let reply = self.manualReply else { return }
                    if box.closed {
                        self.manualReply = nil
                        reply.resume(throwing: FetchError.challengeBlocked)
                        return
                    }
                    let html = (try? await view.evaluateJavaScript("document.documentElement.outerHTML")) as? String ?? ""
                    if !html.isEmpty, !VSThemesParser.isChallengePage(html: html) {
                        self.manualReply = nil
                        reply.resume(returning: ())
                        return
                    }
                }
                if let reply = self?.manualReply {
                    self?.manualReply = nil
                    reply.resume(throwing: FetchError.challengeBlocked)
                }
            }
        }
    }

    // MARK: - 下载取链

    /// 开启 NSFW 时在 HTTP 请求发出前预写入 `confirmAdult=1` Cookie，
    /// 避免首跳 GET `detailURL` / `do=download` 缺少站点年龄确认 Cookie。
    private func ensureAdultCookieIfNeeded() async {
        guard VSThemesService.showNSFWEnabled else { return }
        let properties: [HTTPCookiePropertyKey: Any] = [
            .domain: "vsthemes.org",
            .path: "/",
            .name: "confirmAdult",
            .value: "1",
            .secure: "TRUE",
            .expires: Date().addingTimeInterval(86400)
        ]
        if let cookie = HTTPCookie(properties: properties) {
            await WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie)
        }
    }

    private func captureSignedURL(detailURL: URL) async throws -> URLRequest {
        await ensureAdultCookieIfNeeded()
        // 三级策略顺序：
        // 0) 站点原生 click（popup 中转）；
        // 1) 同窗显式 Referer + 最新 hash（避免 popup/noopener 丢 Referer）；
        // 2) 同窗显式 Referer + 切换镜像节点（例如 node=2 异常时切回主节点 node=1）。
        let strategies: [DownloadCaptureStrategy] = [
            .nativeClick,
            .directReferer(useAlternateNode: false),
            .directReferer(useAlternateNode: true)
        ]
        var lastError: Error = FetchError.downloadPageError
        var manualChallengeDone = false

        for (index, strategy) in strategies.enumerated() {
            do {
                return try await captureSignedURLOnce(detailURL: detailURL, strategy: strategy, attemptIndex: index)
            } catch FetchError.nsfwLocked {
                throw FetchError.nsfwLocked
            } catch FetchError.noDownloadButton {
                throw FetchError.noDownloadButton
            } catch let failure as DownloadAttemptFailure {
                switch failure {
                case .challengeRequired:
                    if !manualChallengeDone {
                        manualChallengeDone = true
                        try await presentManualVerification(url: detailURL)
                        do {
                            return try await captureSignedURLOnce(detailURL: detailURL, strategy: .nativeClick, attemptIndex: index)
                        } catch {
                            lastError = error
                        }
                    } else {
                        lastError = FetchError.challengeBlocked
                    }
                case .manualVerificationPage(let pageURL):
                    // 下载中转页要求人工交互验证（如 dnew 验证码）：弹出可见窗口由用户自行完成。
                    return try await presentManualDownloadWindow(url: pageURL, referer: detailURL)
                case .referrerOrHashError(let snippet):
                    AppLogger.warn(.download, "VSThemes 下载页 Referer/hash 校验异常，切换策略重试", metadata: [
                        "attempt": String(index),
                        "url": detailURL.absoluteString,
                        "snippet": snippet
                    ])
                    lastError = FetchError.downloadPageError
                case .serverHTMLError(let summary):
                    AppLogger.warn(.download, "VSThemes 下载页返回 HTML，尝试下一策略", metadata: [
                        "attempt": String(index),
                        "url": detailURL.absoluteString,
                        "summary": summary
                    ])
                    lastError = summary.isEmpty ? FetchError.downloadPageError : FetchError.downloadServerError(summary)
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func captureSignedURLOnce(
        detailURL: URL,
        strategy: DownloadCaptureStrategy,
        attemptIndex: Int
    ) async throws -> URLRequest {
        // 单次加载详情页并直接在其上取链，避免连发两次详情页请求触发站方限频或递归覆盖 defer。
        let view = makeWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        let window = makeWindow(width: 1280, height: 800, x: 180, y: 180)
        window.contentView = view
        window.title = "VSThemes"
        // alpha 0 = 完全透明（无鬼影），但 isVisible=true / visibilityState=visible，
        // 仍过站点 Turnstile/PoW 可见性检查（实测：屏外会 hidden 破坏过盾，故留屏内）。
        window.alphaValue = 0.0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.stationary, .ignoresCycle]
        window.orderFrontRegardless()
        webView = view
        let id = UUID()
        pageID = id
        powReloads = 0
        downloadPoWReloads = 0
        isAwaitingDirectDownload = false
        lastDownloadHTTPStatus = nil
        lastDownloadDetailURL = detailURL
        armPageTimeout(id, seconds: 45)
        defer {
            pageTimeout?.cancel(); pageTimeout = nil
            powReloadTask?.cancel(); powReloadTask = nil
            captureTimeout?.cancel(); captureTimeout = nil
            downloadPoWReloadTask?.cancel(); downloadPoWReloadTask = nil
            isAwaitingDirectDownload = false
            releaseChild()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            window.orderOut(nil)
            removeCloseObserver(for: window)
            webView = nil
            pageID = nil
            pageReply = nil
            signedURLReply = nil
        }

        var clickHTML = try await withCheckedThrowingContinuation { (reply: CheckedContinuation<String, Error>) in
            self.pageReply = reply
            view.load(URLRequest(url: detailURL))
        }
        if VSThemesParser.isChallengePage(html: clickHTML) {
            try await presentManualVerification(url: detailURL)
            clickHTML = try await reloadPageInView(view, url: detailURL, id: id, seconds: 45)
            guard !VSThemesParser.isChallengePage(html: clickHTML) else { throw FetchError.challengeBlocked }
        }
        if VSThemesParser.didRedirectAwayToHome(requested: detailURL, landed: view.url) {
            clickHTML = try await reloadPageInView(view, url: detailURL, id: id, seconds: 45)
        }

        let detail = try VSThemesParser.parseDetail(html: clickHTML, pageURL: detailURL)
        lastDownloadNode = detail.downloadNode
        lastDownloadUserID = detail.pageUserID ?? 0

        guard !detail.nsfwLocked else {
            AppLogger.warn(.download, "VSThemes 下载被 NSFW 门拦截", metadata: [
                "url": detailURL.absoluteString,
                "buttonDisabled": String(detail.buttonDisabled),
                "hasImageCensor": String(detail.hasImageCensor),
                "pageUserID": detail.pageUserID.map(String.init) ?? "nil",
                "hasHash": String(detail.downloadHash != nil)
            ])
            throw FetchError.nsfwLocked
        }
        guard let downloadHash = detail.downloadHash, !downloadHash.isEmpty else {
            throw FetchError.noDownloadButton
        }

        AppLogger.info(.download, "VSThemes 开始取链", metadata: [
            "attempt": String(attemptIndex),
            "url": detailURL.absoluteString,
            "node": String(detail.downloadNode),
            "pageUserID": detail.pageUserID.map(String.init) ?? "0",
            "isNSFW": String(detail.isNSFW),
            "hasImageCensor": String(detail.hasImageCensor)
        ])

        let directRequest: URLRequest?
        switch strategy {
        case .nativeClick:
            directRequest = nil
        case .directReferer(let useAlternateNode):
            let newsID = VSThemesParser.newsID(from: detailURL) ?? ""
            let targetNode = useAlternateNode ? (detail.downloadNode == 1 ? 2 : 1) : detail.downloadNode
            lastDownloadNode = targetNode
            guard let directURL = VSThemesParser.directDownloadURL(
                newsID: newsID,
                hash: downloadHash,
                node: targetNode,
                userID: detail.pageUserID ?? 0
            ) else {
                throw FetchError.noDownloadButton
            }
            var request = URLRequest(url: directURL)
            request.setValue(detailURL.absoluteString, forHTTPHeaderField: "Referer")
            directRequest = request
        }

        armCaptureTimeout(seconds: 40)

        return try await withCheckedThrowingContinuation { (reply: CheckedContinuation<URLRequest, Error>) in
            self.signedURLReply = reply
            if let directRequest {
                self.isAwaitingDirectDownload = true
                view.load(directRequest)
            } else {
                // 合成 click：优先点击 PC zip 主按钮（排除 Android mpkg 按钮）。
                view.evaluateJavaScript("""
                (() => { const b = document.querySelector('[data-download]:not([data-download-mpkg])') || document.querySelector('[data-download]');
                  if (!b || b.classList.contains('disabled')) return 'nobtn';
                  b.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, view: window}));
                  return 'clicked'; })()
                """) { [weak self] result, _ in
                    MainActor.assumeIsolated {
                        guard let self, (result as? String) != "clicked", let pending = self.signedURLReply else { return }
                        self.signedURLReply = nil
                        pending.resume(throwing: FetchError.noDownloadButton)
                    }
                }
            }
        }
    }

    /// 当站方下载页要求人工交互验证（如 dnew Turnstile）时，弹出可见窗口由用户自行完成并捕获下载请求。
    private func presentManualDownloadWindow(url: URL, referer: URL) async throws -> URLRequest {
        let view = makeWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768))
        let box = LoginBox()
        let window = makeWindow(width: 1024, height: 768, x: 180, y: 160, resizable: true, isUserFacing: true) { [weak self] in
            box.closed = true
            if let reply = self?.signedURLReply {
                self?.signedURLReply = nil
                reply.resume(throwing: FetchError.challengeBlocked)
            }
        }
        window.contentView = view
        window.title = LocalizationService.shared.t("VSThemes 网站验证")
        window.center()
        manualDownloadWindow = window
        manualDownloadWebView = view
        showUserFacingWindow(window)
        defer {
            captureTimeout?.cancel(); captureTimeout = nil
            releaseChild()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            window.orderOut(nil)
            unregisterUserFacingWindow(window)
            removeCloseObserver(for: window)
            manualDownloadWindow = nil
            manualDownloadWebView = nil
            signedURLReply = nil
            notifyUserFacingWindowChanged()
        }
        armCaptureTimeout(seconds: 120)
        var req = URLRequest(url: url)
        req.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        view.load(req)
        return try await withCheckedThrowingContinuation { (reply: CheckedContinuation<URLRequest, Error>) in
            if box.closed {
                reply.resume(throwing: FetchError.challengeBlocked)
                return
            }
            self.signedURLReply = reply
        }
    }

    private func armCaptureTimeout(seconds: TimeInterval) {
        captureTimeout?.cancel()
        captureTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, let reply = self.signedURLReply else { return }
            self.signedURLReply = nil
            reply.resume(throwing: FetchError.downloadPageError)
        }
    }

    private func releaseChild() {
        downloadChild?.navigationDelegate = nil
        downloadChild?.uiDelegate = nil
        downloadChild?.stopLoading()
        downloadChild = nil
        if let childWindow {
            childWindow.orderOut(nil)
            removeCloseObserver(for: childWindow)
        }
        childWindow = nil
    }

    /// 是否为登录/授权类弹窗（而非下载中转）。
    ///
    /// 判据取并集，宁可多开可见窗也不要把授权页藏起来：
    /// - 目标是已知身份 provider 域（Yandex passport / VK oauth / Google accounts / Apple ID / X…）；
    /// - 目标或来源路径含 auth/login/oauth/social/suggest 等站点授权入口；
    /// - 来源页本身就是登录页（`/login.html`）：其上任何弹窗都按授权处理。
    nonisolated static func isAuthPopup(url: URL?, source: URL?) -> Bool {
        let authHosts = [
            "passport.yandex", "oauth.yandex", "id.yandex",
            "oauth.vk.com", "login.vk.com", "id.vk.com", "vk.com",
            "accounts.google", "accounts.youtube",
            "appleid.apple.com", "api.twitter.com", "twitter.com", "x.com",
            "oauth.ok.ru", "connect.ok.ru", "login.microsoftonline.com",
        ]
        func hasAuthPath(_ u: URL?) -> Bool {
            guard let u else { return false }
            // 站点授权入口在 query 上：`index.php?do=auth-social&provider=yandex`，
            // 只看 path 会漏判（单测 auth.siteSocial 实锤）。
            let haystack = (u.path + "?" + (u.query ?? "")).lowercased()
            return haystack.contains("auth") || haystack.contains("login")
                || haystack.contains("oauth") || haystack.contains("signin")
        }
        if let host = url?.host?.lowercased(),
           authHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) || host.hasPrefix($0) }) {
            return true
        }
        if hasAuthPath(url) { return true }
        if let src = source?.path.lowercased(), src.contains("login") { return true }
        return false
    }

    /// 可见授权弹窗：用户在里面自己完成第三方登录，App 不接触凭据。
    private func makeAuthPopup(configuration: WKWebViewConfiguration) -> WKWebView {
        let child = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 720), configuration: configuration)
        child.navigationDelegate = self
        child.uiDelegate = self
        let window = makeWindow(width: 520, height: 720, x: 260, y: 160, resizable: true, isUserFacing: true) { [weak self] in
            self?.authPopupClosed()
        }
        window.contentView = child
        window.title = LocalizationService.shared.t("vsthemes.login.title")
        window.level = .normal
        window.center()
        showUserFacingWindow(window)
        authChild = child
        authWindow = window
        return child
    }

    /// 授权窗被用户关闭：只回收该窗，登录轮询继续按 userid 判定结果。
    private func authPopupClosed() {
        authChild?.navigationDelegate = nil
        authChild?.uiDelegate = nil
        authChild = nil
        if let authWindow {
            unregisterUserFacingWindow(authWindow)
            removeCloseObserver(for: authWindow)
        }
        authWindow = nil
        notifyUserFacingWindowChanged()
    }

    private var authChild: WKWebView?
    private var authWindow: NSWindow?

    /// 签名直链校验：host 白名单 + X-Amz-Signature（防误取 HTML）。
    static func validatedSignedRequest(_ request: URLRequest) -> URLRequest? {
        guard let url = request.url, let host = url.host?.lowercased(),
              signedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              url.absoluteString.contains("X-Amz-Signature") else { return nil }
        return request
    }

    // MARK: - WKUIDelegate

    nonisolated func webView(_ webView: WKWebView,
                             createWebViewWith configuration: WKWebViewConfiguration,
                             for navigationAction: WKNavigationAction,
                             windowFeatures: WKWindowFeatures) -> WKWebView? {
        MainActor.assumeIsolated {
            let target = navigationAction.request.url
            // 弹窗分两类，绝不能一律建成隐形窗：
            // ① 下载中转（do=download / 签名直链）：隐形，取 originalRequest 后即关；
            // ② 登录 OAuth（Yandex/VK/Google/Apple/X…）：必须可见可交互，
            //    否则用户点「用 Google 登录」开出的是 alpha 0.02 的窗，表现为「点了没反应」
            //    （2026-12-08 用户实测）。
            if Self.isAuthPopup(url: target, source: webView.url) {
                return self.makeAuthPopup(configuration: configuration)
            }
            // popup 子 webView 天然带详情页 Referer；强引用 + 挂可见窗防瞬取消。
            let child = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            child.navigationDelegate = self
            child.uiDelegate = self
            let window = self.makeWindow(width: 800, height: 600, x: 220, y: 220)
            window.contentView = child
            window.title = "VSThemes download"
            window.alphaValue = 0.0
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.stationary, .ignoresCycle]
            window.orderFrontRegardless()
            self.downloadChild = child
            self.childWindow = window
            return child
        }
    }

    nonisolated func webView(_ webView: WKWebView,
                             runJavaScriptAlertPanelWithMessage message: String,
                             initiatedByFrame frame: WKFrameInfo,
                             completionHandler: @escaping @MainActor @Sendable () -> Void) {
        MainActor.assumeIsolated { completionHandler() }
    }

    nonisolated func webView(_ webView: WKWebView,
                             runJavaScriptConfirmPanelWithMessage message: String,
                             initiatedByFrame frame: WKFrameInfo,
                             completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        MainActor.assumeIsolated {
            // 站点成人页会弹 confirm("To view it, confirm that you are already 18 years old")，
            // 未实现此委托时 WKWebView 默认返回 false 并被脚本跳转回首页。
            // 用户已显式选择 NSFW 分级时放行，否则拒绝。
            let isAdultConfirm = message.localizedCaseInsensitiveContains("18")
                || message.localizedCaseInsensitiveContains("adult")
                || message.localizedCaseInsensitiveContains("nsfw")
            if isAdultConfirm {
                completionHandler(VSThemesService.showNSFWEnabled)
            } else {
                completionHandler(false)
            }
        }
    }

    // MARK: - WKNavigationDelegate

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated {
            if webView === self.bgWebView {
                self.teardownPersistentBGWebView()
            }
            if webView === self.mobileWebView {
                self.teardownPersistentMobileWebView()
            }
            if webView === self.webView, let id = self.pageID {
                self.failPage(id, error: FetchError.pageTimeout)
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            self.handleNavigationFailure(webView: webView, error: error)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            self.handleNavigationFailure(webView: webView, error: error)
        }
    }

    private func handleNavigationFailure(webView: WKWebView, error: Error) {
        let nsError = error as NSError
        // PoW 重定向、手动取消、以及转交 WKDownload 都会正常抛 -999 / WebKit 102，不能当成导航失败。
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        if webView === self.webView, let id = self.pageID, self.pageReply != nil {
            self.failPage(id, error: error)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            // 情况 1：主页面加载（列表 / 详情 / 排序）
            if webView === self.webView, self.pageReply != nil {
                webView.evaluateJavaScript("""
                document.querySelector('section.nospace > a.button.nospace[href="#"]')?.click();
                document.documentElement.outerHTML
                """) { [weak self] result, _ in
                    guard let self, let html = result as? String else { return }
                    guard webView === self.webView else { return }
                    // PoW 壳页：等页面自身解出 nonce 并 reload；8s 未跳走则主动 reload。
                    if VSThemesParser.isPoWShellPage(html: html) {
                        self.powReloadTask?.cancel()
                        self.powReloadTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 8_000_000_000)
                            guard let self, !Task.isCancelled, self.pageReply != nil,
                                  self.powReloads < 6 else { return }
                            self.powReloads += 1
                            webView.reload()
                        }
                        return
                    }
                    if let reply = self.pageReply {
                        self.pageReply = nil
                        self.pageTimeout?.cancel()
                        self.powReloadTask?.cancel()
                        self.siteVerified = !VSThemesParser.isChallengePage(html: html)
                        self.siteLoggedIn = VSThemesParser.isLoggedIn(html: html)
                        if let name = VSThemesParser.parseUsername(html: html) {
                            self.siteUsername = name
                        } else if !self.siteLoggedIn {
                            self.siteUsername = nil
                        }
                        reply.resume(returning: html)
                    }
                }
                return
            }

            // 情况 2：下载中转页返回 HTML（不再在 decidePolicyFor 盲目取消，允许 PoW 自解并精准判因）
            let isDownloadInspectTarget = self.signedURLReply != nil && (
                webView === self.downloadChild
                || (webView === self.webView && self.isAwaitingDirectDownload)
                || webView === self.manualDownloadWebView
            )
            guard isDownloadInspectTarget else { return }

            webView.evaluateJavaScript("""
            (() => JSON.stringify({
              url: location.href,
              title: document.title || '',
              text: (document.body?.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 400),
              html: document.documentElement.outerHTML
            }))()
            """) { [weak self, weak webView] result, _ in
                guard let self, let webView, self.signedURLReply != nil,
                      let raw = result as? String,
                      let data = raw.data(using: .utf8),
                      let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let html = info["html"] as? String else { return }

                let landedURLString = info["url"] as? String ?? webView.url?.absoluteString ?? ""
                let landedURL = URL(string: landedURLString) ?? webView.url
                let title = info["title"] as? String ?? ""
                let text = info["text"] as? String ?? ""

                // 忽略尚未跳转的空白页
                if landedURLString.isEmpty || landedURLString == "about:blank" { return }

                // 若中转页直接内嵌签名直链，立即放行返回。
                if let directZipURL = VSThemesParser.extractSignedZipURL(from: html),
                   let validated = Self.validatedSignedRequest(URLRequest(url: directZipURL)),
                   let reply = self.signedURLReply {
                    self.signedURLReply = nil
                    self.downloadPoWReloadTask?.cancel()
                    reply.resume(returning: validated)
                    return
                }

                // 人工下载验证窗口交由用户自行交互，不自动报错退出。
                if webView === self.manualDownloadWebView { return }

                // 中转页命中 PoW 壳：等页面自解并自动重载跳转 .zip。
                if VSThemesParser.isPoWShellPage(html: html) {
                    self.downloadPoWReloadTask?.cancel()
                    self.downloadPoWReloadTask = Task { @MainActor [weak self, weak webView] in
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        guard let self, let webView, !Task.isCancelled, self.signedURLReply != nil,
                              self.downloadPoWReloads < 3 else { return }
                        self.downloadPoWReloads += 1
                        webView.reload()
                    }
                    return
                }

                self.downloadPoWReloadTask?.cancel()
                guard let reply = self.signedURLReply else { return }

                let statusText = self.lastDownloadHTTPStatus.map(String.init) ?? "nil"
                AppLogger.warn(.download, "VSThemes do=download 返回 HTML 页", metadata: [
                    "status": statusText,
                    "landedURL": landedURLString,
                    "detailURL": self.lastDownloadDetailURL?.absoluteString ?? "",
                    "node": String(self.lastDownloadNode),
                    "userid": String(self.lastDownloadUserID),
                    "title": title,
                    "text": String(text.prefix(240))
                ])

                if VSThemesParser.isChallengePage(html: html) {
                    self.signedURLReply = nil
                    reply.resume(throwing: DownloadAttemptFailure.challengeRequired)
                    return
                }
                if VSThemesParser.isNSFWDownloadBlockedPage(text: text, landedURL: landedURL) {
                    self.signedURLReply = nil
                    reply.resume(throwing: FetchError.nsfwLocked)
                    return
                }
                if VSThemesParser.isDownloadCaptchaPage(html: html) {
                    self.signedURLReply = nil
                    reply.resume(throwing: DownloadAttemptFailure.manualVerificationPage(landedURL ?? self.lastDownloadDetailURL ?? URL(string: VSThemesParser.siteOrigin)!))
                    return
                }
                if VSThemesParser.isDownloadErrorPage(html: html) {
                    self.signedURLReply = nil
                    reply.resume(throwing: DownloadAttemptFailure.referrerOrHashError(String(text.prefix(160))))
                    return
                }

                let summary = !text.isEmpty ? String(text.prefix(120)) : title
                self.signedURLReply = nil
                reply.resume(throwing: DownloadAttemptFailure.serverHTMLError(summary))
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView,
                             decidePolicyFor navigationResponse: WKNavigationResponse,
                             decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        MainActor.assumeIsolated {
            let mime = navigationResponse.response.mimeType ?? ""
            let url = navigationResponse.response.url?.absoluteString ?? ""
            let httpResponse = navigationResponse.response as? HTTPURLResponse
            let disposition = (httpResponse?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
            // 授权窗内的下载判定必须排除：第三方登录页可能返回 octet-stream，
            // 一律转 download 会把授权流程打断。
            let isAuthWeb = webView === self.authChild || webView === self.loginWebView
            if !isAuthWeb,
               mime == "application/zip"
                || mime == "application/octet-stream"
                || url.contains(".zip")
                || (disposition.contains("attachment") && disposition.contains(".zip")) {
                decisionHandler(.download)
                return
            }
            if !isAuthWeb,
               (webView === self.downloadChild || (webView === self.webView && self.isAwaitingDirectDownload) || webView === self.manualDownloadWebView),
               mime == "text/html" {
                // 记录 HTTP 状态码并放行加载，交由 didFinish 识别 PoW / NSFW 拦截 / Referer 错误 / 验证码页。
                self.lastDownloadHTTPStatus = httpResponse?.statusCode
                decisionHandler(.allow)
                return
            }
            decisionHandler(.allow)
        }
    }

    nonisolated func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        MainActor.assumeIsolated { self.handoff(download) }
    }

    nonisolated func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        MainActor.assumeIsolated { self.handoff(download) }
    }

    private func handoff(_ download: WKDownload) {
        guard let request = download.originalRequest,
              let validated = Self.validatedSignedRequest(request) else {
            AppLogger.warn(.download, "VSThemes 签名直链校验未通过", metadata: [
                "url": download.originalRequest?.url?.absoluteString ?? "nil"
            ])
            download.cancel()
            if let reply = signedURLReply {
                signedURLReply = nil
                reply.resume(throwing: FetchError.invalidSignedURL)
            }
            return
        }
        download.cancel()
        if let reply = signedURLReply {
            signedURLReply = nil
            reply.resume(returning: validated)
        }
    }

    // MARK: - WKDownloadDelegate（收包即取消，字节流归 URLSession）

    nonisolated func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                              suggestedFilename: String,
                              completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        MainActor.assumeIsolated { completionHandler(nil) }
    }

    nonisolated func downloadDidFinish(_ download: WKDownload) {}

    nonisolated func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {}
}