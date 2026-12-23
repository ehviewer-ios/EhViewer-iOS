import SwiftUI
import WebKit
import EhCore
import EhNetwork

// MARK: - 网页登录

/// 网页登录。对应 Android `WebViewSignInScene`：加载论坛登录页，每次页面加载完成读取 cookie，
/// 拿到 ipb_member_id 与 ipb_pass_hash 即视为成功（见 `EhNetwork/Cookie/WebViewSignIn.swift`）
struct WebSignInView: View {
    @Environment(AppModel.self) private var model
    /// 账号密码登录被 Cloudflare 拦截时转到这里：页面加载后自动填入并提交（只提交一次）
    var credentials: (username: String, password: String)?
    let onSuccess: (String?) -> Void
    var onSwitchToCookie: (() -> Void)? = nil
    @State private var submitted = false
    @State private var progress: Double = 0
    @State private var done = false
    @State private var webView: WKWebView?
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var loadError: Error?
    @State private var openedSession: UUID?
    @State private var openedMemberID: String?
    @State private var openedSignedIn = false

    var body: some View {
        VStack(spacing: 0) {
            Label(credentials == nil
                  ? "网页登录直接连接站点。如出现人机验证，请按页面提示完成。网络受限时请改用 Cookie 登录。"
                  : "论坛开启了人机验证，正在通过网页登录。如出现验证，请按页面提示完成，账号密码会自动填入。",
                  systemImage: "info.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(.bar)
            if progress < 1 {
                ProgressView(value: progress).progressViewStyle(.linear)
            }
            ZStack {
                // 使用持久数据存储：通过人机验证得到的 cf_clearance 可供之后读取个人资料复用；先等待可能正在进行的登出清理
                EhWebView(
                    url: WebViewSignIn.signInURL,
                    persistent: true,
                    beforeLoad: { await model.webSignOutTask?.value },
                    progress: $progress,
                    onCreate: { webView = $0 },
                    onStart: { loadError = nil },
                    onError: { err in loadError = err }
                ) { webView in
                    loadError = nil
                    canGoBack = webView.canGoBack
                    canGoForward = webView.canGoForward
                    webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                        Task { @MainActor in
                            guard !done else { return }
                            if model.cookieStore.importWebViewLoginCookies(httpCookies: cookies) {
                                done = true
                                onSuccess(nil)
                            } else {
                                autofill(webView)
                            }
                        }
                    }
                }
                if let loadError {
                    ContentUnavailableView {
                        Label("页面加载失败", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(loadError.localizedDescription)
                    } actions: {
                        Button("重试") {
                            self.loadError = nil
                            if webView?.url != nil {
                                webView?.reload()
                            } else {
                                webView?.load(URLRequest(url: WebViewSignIn.signInURL))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        if let onSwitchToCookie {
                            Button("改用 Cookie 登录", action: onSwitchToCookie)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground))
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button {
                    webView?.goBack()
                } label: {
                    Label("后退", systemImage: "chevron.backward")
                }
                .disabled(!canGoBack)
                Button {
                    webView?.goForward()
                } label: {
                    Label("前进", systemImage: "chevron.forward")
                }
                .disabled(!canGoForward)
                Spacer()
                Button {
                    loadError = nil
                    if webView?.url != nil { webView?.reload() } else { webView?.load(URLRequest(url: WebViewSignIn.signInURL)) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
        }
    }
}

extension WebSignInView {
    /// 登录表单出现后自动填入账号密码并提交（限定论坛域名，只提交一次）
    fileprivate func autofill(_ webView: WKWebView) {
        guard let credentials, !submitted,
              webView.url?.host?.lowercased() == "forums.e-hentai.org" else { return }
        submitted = true
        func js(_ s: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
            return String(decoding: data, as: UTF8.self) + "[0]"
        }
        let script = """
        (function(){
          var u = document.querySelector('input[name="UserName"]');
          var p = document.querySelector('input[name="PassWord"]');
          if (!u || !p || !u.form) return 'noform';
          u.value = \(js(credentials.username));
          p.value = \(js(credentials.password));
          var c = u.form.querySelector('input[name="CookieDate"]');
          if (c) c.checked = true;
          u.form.submit();
          return 'submitted';
        })()
        """
        webView.evaluateJavaScript(script) { result, _ in
            if (result as? String) != "submitted" { submitted = false }
        }
    }
}

// MARK: - 站点页面（uconfig / mytags）

/// 带登录 Cookie 的站点网页。关闭时把站点 cookie（uconfig 等）同步回 `cookieStore`。
/// 对应 Android `UConfigActivity` / `MyTagsActivity`
struct SiteWebPage: View {
    @Environment(AppModel.self) private var model
    let title: String
    let url: URL
    var onClose: (() -> Void)? = nil
    @State private var progress: Double = 0
    @State private var webView: WKWebView?
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var loadError: Error?
    @State private var openedSession: UUID?
    @State private var openedMemberID: String?
    @State private var openedSignedIn = false

    var body: some View {
        VStack(spacing: 0) {
            if progress < 1 {
                ProgressView(value: progress).progressViewStyle(.linear)
            }
            ZStack {
                EhWebView(
                    url: url,
                    persistent: false,
                    cookies: model.cookieStore.exportHTTPCookies(),
                    progress: $progress,
                    onCreate: { webView = $0 },
                    onStart: { loadError = nil },
                    onError: { loadError = $0 },
                    onFinish: { wv in
                        loadError = nil
                        canGoBack = wv.canGoBack
                        canGoForward = wv.canGoForward
                    }
                )
                if let loadError {
                    ErrorStateView(error: loadError) {
                        self.loadError = nil
                        if webView?.url != nil {
                            webView?.reload()
                        } else {
                            webView?.load(URLRequest(url: url))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground))
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("刷新", systemImage: "arrow.clockwise") {
                        loadError = nil
                        if webView?.url != nil { webView?.reload() } else { webView?.load(URLRequest(url: url)) }
                    }
                    Link(destination: url) { Label("在 Safari 中打开", systemImage: "safari") }
                } label: {
                    Label("更多", systemImage: MoreMenuIcon.systemName)
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button { webView?.goBack() } label: { Label("后退", systemImage: "chevron.backward") }
                    .disabled(!canGoBack)
                Button { webView?.goForward() } label: { Label("前进", systemImage: "chevron.forward") }
                    .disabled(!canGoForward)
                Spacer()
                Button {
                    loadError = nil
                    if webView?.url != nil { webView?.reload() } else { webView?.load(URLRequest(url: url)) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
        }
        .onAppear {
            if openedSession == nil {
                openedSession = model.accountSession
                openedMemberID = model.cookieStore.identityCookies().memberId
                openedSignedIn = model.isSignedIn
            }
        }
        .onDisappear {
            syncCookies(then: onClose)
        }
    }

    /// 对应 `UConfigActivity.onDestroy`：表里站共享页面上的 cookie（校验会话未切换后再写回，并等待完成后触发 onClose）
    private func syncCookies(then completion: (() -> Void)?) {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else {
            completion?()
            return
        }
        let host = url.host ?? ""
        let model = model
        let session = openedSession
        let memberID = openedMemberID
        let wasSignedIn = openedSignedIn
        store.getAllCookies { cookies in
            let header = cookies
                .filter { c in
                    let d = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
                    return host == d || host.hasSuffix("." + d)
                }
                .filter { ![EhCookieStore.keyMemberId, EhCookieStore.keyPassHash, EhCookieStore.keyIgneous].contains($0.name) }
                .map { "\($0.name)=\($0.value)" }
                .joined(separator: "; ")
            Task { @MainActor in
                let stillSameSession: Bool
                if let session {
                    stillSameSession = wasSignedIn
                        ? model.isCurrentSession(session, memberID: memberID)
                        : (model.accountSession == session && !model.isSignedIn)
                } else {
                    stillSameSession = false
                }
                if !header.isEmpty, stillSameSession {
                    model.cookieStore.importSharedSiteCookies(cookieHeader: header)
                }
                completion?()
            }
        }
    }
}

/// 站点设置（uconfig.php）
struct UConfigView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SiteWebPage(title: "站点设置", url: URL(string: EhURL.uconfig(model.site))!)
    }
}

// MARK: - WKWebView 封装

struct EhWebView: UIViewRepresentable {
    let url: URL
    /// false 时使用非持久数据存储（不与其他页面共享 cookie）
    var persistent = false
    /// 加载前写入的 cookie
    var cookies: [HTTPCookie] = []
    /// 加载前等待的前置异步操作（如登出清理）
    var beforeLoad: (@MainActor () async -> Void)?
    @Binding var progress: Double
    var onCreate: (WKWebView) -> Void = { _ in }
    var onStart: () -> Void = {}
    var onError: (Error) -> Void = { _ in }
    var onFinish: (WKWebView) -> Void

    init(url: URL, persistent: Bool = false, cookies: [HTTPCookie] = [],
         beforeLoad: (@MainActor () async -> Void)? = nil, progress: Binding<Double>,
         onCreate: @escaping (WKWebView) -> Void = { _ in },
         onStart: @escaping () -> Void = {},
         onError: @escaping (Error) -> Void = { _ in },
         onFinish: @escaping (WKWebView) -> Void) {
        self.url = url
        self.persistent = persistent
        self.cookies = cookies
        self.beforeLoad = beforeLoad
        _progress = progress
        self.onCreate = onCreate
        self.onStart = onStart
        self.onError = onError
        self.onFinish = onFinish
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = persistent ? .default() : .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        // 使用 WKWebView 默认（Safari）UA：与 WebKit 内核特征一致，Cloudflare 人机验证才能通过
        context.coordinator.observe(webView)
        let store = config.websiteDataStore.httpCookieStore
        let cookies = cookies
        let beforeLoad = beforeLoad
        let url = url
        let onCreate = onCreate
        Task { @MainActor in
            onCreate(webView)
            await beforeLoad?()
            for c in cookies { await store.setCookie(c) }
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        coordinator.observation = nil
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: EhWebView
        var observation: NSKeyValueObservation?

        init(_ parent: EhWebView) { self.parent = parent }

        func observe(_ webView: WKWebView) {
            observation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
                guard let progress = change.newValue else { return }
                Task { @MainActor [weak self] in self?.parent.progress = progress }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.onStart()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.progress = 1
            parent.onFinish(webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.progress = 1
            reportIfNeeded(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.progress = 1
            reportIfNeeded(error)
        }

        private func reportIfNeeded(_ error: Error) {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
            if ns.domain == "WebKitErrorDomain", ns.code == 102 { return }
            parent.onError(error)
        }
    }
}
