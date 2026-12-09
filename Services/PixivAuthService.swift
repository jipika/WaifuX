import Foundation
import WebKit

// MARK: - Pixiv 认证服务
///
/// 管理 Pixiv 登录状态和 cookie 桥接。
/// 登录通过 WKWebView 内嵌页面完成，cookie 桥接到 HTTPCookieStorage.shared
/// 供 PixivService 的 URLSession 请求自动携带。
@MainActor
class PixivAuthService: ObservableObject {
    static let shared = PixivAuthService()

    // MARK: - Published State

    /// 是否已登录
    @Published private(set) var isLoggedIn: Bool = false

    /// Pixiv 用户 ID（登录后从 cookie 或页面提取）
    @Published private(set) var pixivUserID: String?

    /// Pixiv 用户名
    @Published private(set) var pixivUserName: String?

    /// 是否正在检查登录状态
    @Published private(set) var isCheckingLoginState: Bool = false

    /// 是否显示登录窗口
    @Published var showLoginSheet: Bool = false

    // MARK: - Constants

    private let pixivLoginURL = "https://accounts.pixiv.net/login"
    private let pixivHomeURL = "https://www.pixiv.net/"
    private let cookieDomains = ["pixiv.net", ".pixiv.net"]
    private let userIDCookieName = "PHPSESSID"

    // MARK: - Init

    private init() {}

    /// 从 Pixiv Cookie 中提取已登录用户的数字 UID。
    /// Pixiv 会给未登录游客也下发 32 位纯哈希 `PHPSESSID` 和 `device_token`；
    /// 只有真实登录态的 `PHPSESSID` 为 `{numericUserID}_{hash}` 格式且未过期。
    nonisolated static func authenticatedUserID(from cookies: [HTTPCookie], now: Date = Date()) -> String? {
        for cookie in cookies {
            let domain = cookie.domain.lowercased()
            guard domain == "pixiv.net" || domain.hasSuffix(".pixiv.net") else { continue }
            guard cookie.name == "PHPSESSID" else { continue }
            if let expires = cookie.expiresDate, expires <= now { continue }

            let parts = cookie.value.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  !parts[0].isEmpty,
                  !parts[1].isEmpty,
                  parts[0].allSatisfy(\.isASCII),
                  parts[0].allSatisfy(\.isNumber),
                  let uid = Int(parts[0]), uid > 0 else {
                continue
            }
            return String(parts[0])
        }
        return nil
    }

    // MARK: - Public API

    /// 检查当前登录状态（从 HTTPCookieStorage 读取 cookie）
    func checkLoginState() async {
        isCheckingLoginState = true
        defer { isCheckingLoginState = false }

        // 检查 HTTPCookieStorage.shared 中是否有已登录的 Pixiv PHPSESSID
        let cookies = HTTPCookieStorage.shared.cookies ?? []
        let pixivCookies = cookies.filter { cookie in
            cookieDomains.contains(where: { cookie.domain.hasSuffix($0) || cookie.domain == $0 })
        }

        // 调试日志：打印 Pixiv 域下所有 cookie 的名称和长度
        // 仅 DEBUG 构建启用；不打印 value 以防 cookie 泄露到系统日志。
        // 若调试需要 PHPSESSID 明文，可从 ~/Library/HTTPStorages/com.waifux.app.binarycookies 提取。
        #if DEBUG
        if !pixivCookies.isEmpty {
            print("🍪 [PixivAuthService] Pixiv cookies in HTTPCookieStorage.shared (\(pixivCookies.count) total):")
            for c in pixivCookies {
                print("🍪   - domain=\(c.domain) name=\(c.name) valueLen=\(c.value.lengthOfBytes(using: .utf8))")
            }
        } else {
            print("🍪 [PixivAuthService] No Pixiv cookies in HTTPCookieStorage.shared")
        }
        #endif

        if let userID = Self.authenticatedUserID(from: pixivCookies) {
            if pixivUserID != userID {
                pixivUserID = userID
                pixivUserName = nil
            }

            // 尝试获取用户名（如果还没有）
            if pixivUserName == nil {
                await fetchUserInfo(userID: userID)
            }

            isLoggedIn = true
            print("[PixivAuthService] 已登录, userID=\(pixivUserID ?? "unknown"), userName=\(pixivUserName ?? "unknown")")
        } else {
            // 也检查 WKWebsiteDataStore 中是否有已登录 cookie（尚未桥接的情况）
            await checkWKWebViewCookies()
        }
    }
    
    /// 从 Pixiv API 获取用户信息
    private func fetchUserInfo(userID: String) async {
        do {
            // 尝试访问用户作品 API 来验证会话并获取用户名
            let url = URL(string: "https://www.pixiv.net/ajax/user/\(userID)/profile/all")!
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15.7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
            request.setValue("https://www.pixiv.net/", forHTTPHeaderField: "Referer")
            
            let (data, _) = try await URLSession.shared.data(for: request)
            
            // 解析响应获取用户名
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let body = json["body"] as? [String: Any],
               let illusts = body["illusts"] as? [String: Any],
               let firstKey = illusts.keys.first,
               let firstIllust = illusts[firstKey] as? [String: Any],
               let userName = firstIllust["userName"] as? String {
                await MainActor.run {
                    self.pixivUserName = userName
                }
                print("[PixivAuthService] 获取到用户名: \(userName)")
            }
        } catch {
            print("[PixivAuthService] 获取用户信息失败: \(error)")
            // 如果获取失败，至少我们有 userID
        }
    }

    /// 打开登录窗口
    func login() {
        showLoginSheet = true
    }

    /// 登录成功后的回调（由 PixivLoginView 调用）
    func onLoginSuccess() async {
        // 桥接 WKWebsiteDataStore 的 cookie 到 HTTPCookieStorage.shared
        await WebViewCookieSync.syncWKWebsiteDataStoreToSharedHTTPCookieStorage(
            matchingDomains: ["pixiv.net", ".pixiv.net"]
        )

        // 等待 cookie 生效
        try? await Task.sleep(nanoseconds: 500_000_000)

        // 重新检查登录状态（会获取用户信息）
        await checkLoginState()

        // 关闭登录窗口
        showLoginSheet = false
    }

    /// 登出
    func logout() async {
        // 清除 HTTPCookieStorage 中的 Pixiv cookie
        let cookies = HTTPCookieStorage.shared.cookies ?? []
        for cookie in cookies {
            if cookieDomains.contains(where: { cookie.domain.hasSuffix($0) || cookie.domain == $0 }) {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }

        // 清除 WKWebsiteDataStore 中的 Pixiv cookie
        // 注意：不能用 fetchDataRecords + displayName 过滤来删 cookie——
        // WKWebsiteDataRecord 对 cookie 记录的 displayName 通常为域名形式，
        // removeData(ofTypes:for:) 配合 records 删 httpCookieStore 里的 cookie 不可靠，
        // 会残留 PHPSESSID / device_token，导致后续 checkWKWebViewCookies() 误判为已登录。
        // 这里直接通过 httpCookieStore.deleteCookie 逐条删除并 await 完成。
        let dataStore = WKWebsiteDataStore.default()
        let cookieStore = dataStore.httpCookieStore
        let allWkCookies = await cookieStore.allCookies()
        for cookie in allWkCookies {
            if cookieDomains.contains(where: { cookie.domain.hasSuffix($0) || cookie.domain == $0 }) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    cookieStore.delete(cookie) {
                        continuation.resume()
                    }
                }
            }
        }

        // 兜底：再用 fetchDataRecords 清一遍其他网站数据（localStorage / cache 等）
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            dataStore.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
                let pixivRecords = records.filter { record in
                    record.displayName.lowercased().contains("pixiv")
                }
                dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: pixivRecords) {
                    print("[PixivAuthService] 已清除 WKWebsiteDataStore 中的 Pixiv 数据")
                    continuation.resume()
                }
            }
        }

        // 重置状态
        isLoggedIn = false
        pixivUserID = nil
        pixivUserName = nil
        showLoginSheet = false

        print("[PixivAuthService] 已登出")
    }

    // MARK: - Private

    /// 检查 WKWebsiteDataStore 中的 cookie
    private func checkWKWebViewCookies() async {
        let cookieStore = WKWebsiteDataStore.default().httpCookieStore
        let cookies = await cookieStore.allCookies()

        let pixivCookies = cookies.filter { cookie in
            cookie.domain.hasSuffix("pixiv.net") || cookie.domain == "pixiv.net"
        }

        // 调试日志：打印 WKWebsiteDataStore 中 Pixiv 域下的所有 cookie 名称
        #if DEBUG
        if !pixivCookies.isEmpty {
            print("🍪 [PixivAuthService] Pixiv cookies in WKWebsiteDataStore (\(pixivCookies.count) total):")
            for c in pixivCookies {
                print("🍪   - domain=\(c.domain) name=\(c.name) valueLen=\(c.value.lengthOfBytes(using: .utf8))")
            }
        }
        #endif

        if let userID = Self.authenticatedUserID(from: pixivCookies) {
            // 桥接到 HTTPCookieStorage
            await WebViewCookieSync.syncWKWebsiteDataStoreToSharedHTTPCookieStorage(
                matchingDomains: ["pixiv.net", ".pixiv.net"]
            )
            if pixivUserID != userID {
                pixivUserID = userID
                pixivUserName = nil
            }
            if pixivUserName == nil {
                await fetchUserInfo(userID: userID)
            }
            isLoggedIn = true
            print("[PixivAuthService] 从 WKWebView cookie 恢复登录状态, userID=\(userID)")
        } else {
            isLoggedIn = false
            pixivUserID = nil
            pixivUserName = nil
        }
    }
}

// MARK: - WKHTTPCookieStore Extension

extension WKHTTPCookieStore {
    /// 获取所有 cookie（async 版本）
    func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }
}
