import SwiftUI
import WebKit

private final class SLWebRefHolder {
    weak var webView: WKWebView?
}

/// 石榴 H5 容器：把账号登录态（PHPSESSID Cookie + localStorage.userH5）注入后打开目标页面
/// kind: "mine" → 我的；"buying" → 待提交订单详情（需要 orderId）；其他 → 待提交订单列表
struct SLPendingWebView: View {
    let accountID: UUID?
    let kind: String
    let orderId: String

    @Bindable private var store = SLStore.shared
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var reloadToken = 0
    @State private var webRef = SLWebRefHolder()
    @State private var loading = true
    @State private var errorText = ""

    private var account: SLAccount? {
        if let id = accountID { return store.account(id) }
        return store.accounts.first(where: { $0.isReady })
    }

    private var pageTitle: String {
        if kind == "mine" { return "我的" }
        if kind == "buying" { return "待提交订单" }
        return "待领取"
    }

    private var banner: String {
        let name = account.map { store.displayName($0) } ?? "未选择账号"
        if kind == "mine" {
            return "账号：\(name) · 已自动带入登录态，可查看个人资料与订单统计"
        }
        if kind == "buying" {
            return "账号：\(name) · 请按页面提示核对并提交订单，超时订单会自动关闭"
        }
        return "账号：\(name) · 抢到的订单在这里点进详情并尽快提交，超时订单会自动关闭"
    }

    private var targetURLString: String {
        if kind == "mine" { return SLConfig.h5MineURL }
        if kind == "buying" && !orderId.isEmpty { return SLConfig.h5BuyingPrefix + orderId }
        return SLConfig.h5OrderURL
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { webRef.webView?.goBack() } label: { Text("后退") }
                    .disabled(!canGoBack)
                Button { webRef.webView?.goForward() } label: { Text("前进") }
                    .disabled(!canGoForward)
                Spacer()
                Button("刷新") {
                    if webRef.webView != nil { reloadToken += 1 } else { loading = true; errorText = "" }
                }
            }
            .font(.subheadline)
            .foregroundStyle(AppTheme.brand)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(AppTheme.card)

            Text(banner)
                .font(.caption)
                .foregroundStyle(AppTheme.bannerText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(AppTheme.bannerBG)

            if let acc = account, acc.isReady {
                ZStack {
                    SLH5WebView(session: acc.session, userId: acc.serverId, targetURL: targetURLString,
                                reloadToken: reloadToken, loading: $loading,
                                canGoBack: $canGoBack, canGoForward: $canGoForward, webRef: webRef)
                    if loading {
                        ProgressView()
                            .tint(AppTheme.brand)
                            .padding(18)
                            .background(AppTheme.card.opacity(0.95))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(AppTheme.textHint)
                    Text(account == nil ? "账号不存在或已删除，请返回主界面选择已就绪的账号" : "该账号尚未就绪（缺少 Cookie 或账号ID），请先在主界面点「编辑」重新登录")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.bg)
            }
        }
        .background(AppTheme.bg)
        .navigationTitle(pageTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SLH5WebView: UIViewRepresentable {
    let session: String
    let userId: Int64
    let targetURL: String
    let reloadToken: Int
    @Binding var loading: Bool
    @Binding var canGoBack: Bool
    @Binding var canGoForward: Bool
    let webRef: SLWebRefHolder

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        webRef.webView = web
        context.coordinator.load(web, session: session, userId: userId, targetURL: targetURL)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        if reloadToken != context.coordinator.lastReload {
            context.coordinator.lastReload = reloadToken
            context.coordinator.load(web, session: session, userId: userId, targetURL: targetURL)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        var parent: SLH5WebView
        var lastReload = 0
        private var loadToken = 0
        private var didFinishOnce = false
        private var downloadDestinations: [ObjectIdentifier: URL] = [:]

        init(parent: SLH5WebView) { self.parent = parent }

        /// 先写 PHPSESSID Cookie，再拉 H5 用户对象，最后用同源引导页写入 localStorage.userH5 并跳转到目标 hash 路由
        func load(_ web: WKWebView, session: String, userId: Int64, targetURL: String) {
            loadToken += 1
            let token = loadToken
            didFinishOnce = false
            DispatchQueue.main.async { self.parent.loading = true }

            let cookieStore = WKWebsiteDataStore.default().httpCookieStore
            let host = "6.16huixuan.com"
            cookieStore.getAllCookies { [weak self] cookies in
                guard let self = self else { return }
                let olds = cookies.filter { $0.name == SLConfig.cookieName }
                let setNew: () -> Void = {
                    let props: [HTTPCookiePropertyKey: Any] = [
                        .domain: host,
                        .path: "/",
                        .name: SLConfig.cookieName,
                        .value: session,
                        .secure: "TRUE"
                    ]
                    let finish: () -> Void = {
                        Task { @MainActor in
                            let userJson = await SLAPI.fetchH5User(session: session, userId: userId)
                            guard token == self.loadToken else { return }
                            let html = Self.bootstrapHTML(userJson: userJson, targetURL: targetURL)
                            if let base = URL(string: SLConfig.h5BaseURL) {
                                web.loadHTMLString(html, baseURL: base)
                            } else {
                                web.loadHTMLString(html, baseURL: URL(string: SLConfig.baseURL))
                            }
                        }
                    }
                    if let c = HTTPCookie(properties: props) {
                        cookieStore.setCookie(c) { finish() }
                    } else {
                        finish()
                    }
                }
                self.clearCookies(olds, store: cookieStore, index: 0, done: setNew)
            }
        }

        private func clearCookies(_ list: [HTTPCookie], store: WKHTTPCookieStore, index: Int, done: @escaping () -> Void) {
            guard index < list.count else {
                done()
                return
            }
            store.delete(list[index]) { [weak self] in
                self?.clearCookies(list, store: store, index: index + 1, done: done)
            }
        }

        private static func jsString(_ s: String) -> String {
            if let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
               let out = String(data: data, encoding: .utf8), out.count >= 2 {
                // out 形如 ["..."], 去掉首尾 [] 即为合法 JS 字符串字面量
                return String(out.dropFirst().dropLast())
            }
            return "\"\""
        }

        static func bootstrapHTML(userJson: String, targetURL: String) -> String {
            // userJson 已是合法 JSON 对象（含 `<\/` 转义）；作为对象字面量直接交给 JSON.stringify
            var obj = userJson
            let trimmed = obj.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.hasPrefix("{") { obj = "{}" }
            let target = jsString(targetURL)
            return """
            <!doctype html>
            <html><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
            <style>body{font-family:-apple-system;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;color:#888;font-size:14px}</style>
            </head><body><div>正在进入页面…</div>
            <script>
            try{localStorage.removeItem('store');}catch(e){}
            try{localStorage.setItem('userH5', JSON.stringify(\(obj)));}catch(e){}
            window.location.replace(\(target));
            </script>
            </body></html>
            """
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            parent.canGoBack = webView.canGoBack
            parent.canGoForward = webView.canGoForward
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            parent.canGoBack = webView.canGoBack
            parent.canGoForward = webView.canGoForward
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let u = navigationAction.request.url {
                let scheme = u.scheme?.lowercased() ?? ""
                let allowed = ["http", "https", "about", "blob", "data"]
                if !allowed.contains(scheme) {
                    UIApplication.shared.open(u)
                    decisionHandler(.cancel)
                    return
                }
                if navigationAction.shouldPerformDownload {
                    decisionHandler(.download)
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if let http = navigationResponse.response as? HTTPURLResponse,
               (http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") ?? false) {
                decisionHandler(.download)
                return
            }
            // 无法在 WebView 内直接展示的类型（压缩包、文件等）交给下载处理
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.download)
                return
            }
            decisionHandler(.allow)
        }

        // MARK: - WKUIDelegate（target=_blank / window.open 在当前 WebView 内打开）

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let u = navigationAction.request.url {
                let scheme = u.scheme?.lowercased() ?? ""
                if ["http", "https", "about", "blob", "data"].contains(scheme) {
                    webView.load(navigationAction.request)
                } else {
                    UIApplication.shared.open(u)
                }
            }
            return nil
        }

        // MARK: - WKDownloadDelegate（网页下载的图片保存到相册）

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("h5_downloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var name = suggestedFilename.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { name = "image.png" }
            let dest = dir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dest)
            downloadDestinations[ObjectIdentifier(download)] = dest
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let dest = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
            H5MediaSaver.saveDownloadedFile(at: dest)
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
            H5MediaSaver.showToast("保存失败：\(error.localizedDescription)")
        }
    }
}
