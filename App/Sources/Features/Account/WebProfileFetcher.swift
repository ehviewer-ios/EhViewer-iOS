import Foundation
import WebKit
import EhCore
import EhNetwork

/// 用隐藏的 WKWebView 读取论坛个人资料（显示名）。对应 Android `GetProfileScene`：
/// 论坛开启 Cloudflare 人机验证后，普通 HTTP 请求会被拦截，只能在 WebView 中加载（可复用网页登录时
/// 通过验证得到的 cf_clearance）。最多等待 `timeout` 秒，期间每秒检查一次页面中是否出现 `#userlinks`。
@MainActor
final class WebProfileFetcher: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private static var running: [WebProfileFetcher] = []

    static func fetch(cookies: [HTTPCookie], timeout: Int = 20) async -> ProfileParser.Result? {
        let f = WebProfileFetcher()
        running.append(f)
        defer { running.removeAll { $0 === f } }
        return await f.run(cookies: cookies, timeout: timeout)
    }

    private func run(cookies: [HTTPCookie], timeout: Int) async -> ProfileParser.Result? {
        guard !Task.isCancelled else { return nil }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        // 先清除旧账号的身份 Cookie（保留 cf_clearance 以复用 Cloudflare 放行）
        await WebSiteData.clearEhIdentityCookies()
        guard !Task.isCancelled else { return nil }
        for c in cookies {
            guard !Task.isCancelled else { return nil }
            await config.websiteDataStore.httpCookieStore.setCookie(c)
        }
        guard !Task.isCancelled else { return nil }
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView = wv
        wv.load(URLRequest(url: URL(string: EhURL.forums)!))
        defer {
            wv.stopLoading()
            webView = nil
        }
        for _ in 0..<timeout {
            do { try await Task.sleep(for: .seconds(1)) } catch { return nil }
            if Task.isCancelled { return nil }
            let html = (try? await wv.evaluateJavaScript(
                "document.getElementById('userlinks') ? document.documentElement.outerHTML : ''") as? String) ?? ""
            if !html.isEmpty, let r = try? ProfileParser.parseNew(html), r.displayName?.isEmpty == false {
                return r
            }
        }
        return nil
    }
}

/// 网页数据存储中的站点 Cookie 管理（退出登录与换号时清除）
@MainActor
enum WebSiteData {
    private static let identityNames: Set<String> = [
        EhCookieStore.keyMemberId, EhCookieStore.keyPassHash, EhCookieStore.keyIgneous,
        "ipb_session_id", "ipb_coppa", "sk", EhCookieStore.keyUConfig,
    ]

    static func clearEhCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in await store.allCookies() where c.domain.contains("e-hentai.org") || c.domain.contains("exhentai.org") {
            await store.deleteCookie(c)
        }
    }

    static func clearEhIdentityCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in await store.allCookies()
        where (c.domain.contains("e-hentai.org") || c.domain.contains("exhentai.org"))
            && identityNames.contains(c.name) {
            await store.deleteCookie(c)
        }
    }
}
