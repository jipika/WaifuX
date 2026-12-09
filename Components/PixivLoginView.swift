import SwiftUI
import WebKit

// MARK: - Pixiv 登录视图
///
/// 基于 WKWebView 的 Pixiv 登录界面。
/// 用户登录后自动桥接 cookie 到 HTTPCookieStorage.shared。
struct PixivLoginView: NSViewRepresentable {
    @ObservedObject var authService: PixivAuthService

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true

        // 加载 Pixiv 登录页面
        let loginURL = URL(string: "https://accounts.pixiv.net/login")!
        webView.load(URLRequest(url: loginURL))

        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        // 无需更新
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    // MARK: - Coordinator

    class Coordinator: NSObject, WKNavigationDelegate {
        let parent: PixivLoginView

        init(_ parent: PixivLoginView) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 检查是否登录成功（重定向回 pixiv.net 任意主站页，如 `/`、`/en/` 等）
            if let url = webView.url,
               let host = url.host?.lowercased(),
               host == "www.pixiv.net" || host == "pixiv.net" {
                checkLoginStatus(webView: webView)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            print("[PixivLoginView] 导航失败: \(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            print("[PixivLoginView]  provisional 导航失败: \(error.localizedDescription)")
        }

        /// 检查登录状态
        private func checkLoginStatus(webView: WKWebView) {
            Task { @MainActor in
                guard !parent.authService.isLoggedIn else { return }
                let wkCookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                let sharedCookies = HTTPCookieStorage.shared.cookies ?? []
                if PixivAuthService.authenticatedUserID(from: wkCookies) != nil
                    || PixivAuthService.authenticatedUserID(from: sharedCookies) != nil {
                    await parent.authService.onLoginSuccess()
                }
            }
        }
    }
}

// MARK: - Pixiv 登录 Sheet

struct PixivLoginSheet: View {
    @ObservedObject var authService: PixivAuthService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            HStack {
                Text(t("Pixiv 登录"))
                    .font(.headline)
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding()

            Divider()

            // WebView
            PixivLoginView(authService: authService)
                .frame(minWidth: 800, minHeight: 600)

            Divider()

            // 底部提示
            HStack {
                Image(systemName: "info.circle")
                    .foregroundColor(.blue)
                Text(t("登录后可访问更多内容。Cookie 仅存储在本地。"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding()
        }
        .frame(minWidth: 800, minHeight: 700)
        .onChange(of: authService.isLoggedIn) { _, loggedIn in
            if loggedIn {
                dismiss()
            }
        }
    }
}
