import SwiftUI
import WebKit

private final class WebRefHolder {
    weak var webView: WKWebView?
}

struct H5CenterView: View {
    let account: Account
    let kind: H5Kind
    @Environment(\.dismiss) private var dismiss
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var reloadToken = 0
    @State private var webRef = WebRefHolder()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { webRef.webView?.goBack() } label: {
                    Text("后退")
                }
                .disabled(!canGoBack)
                Button { webRef.webView?.goForward() } label: {
                    Text("前进")
                }
                .disabled(!canGoForward)
                Spacer()
                Button("刷新") { reloadToken += 1 }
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

            if account.session.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(AppTheme.textHint)
                    Text("账号不存在或登录信息已失效，请回主界面重新登录该账号")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.bg)
            } else {
                H5WebView(account: account, url: URL(string: kind.url)!, reloadToken: reloadToken,
                          canGoBack: $canGoBack, canGoForward: $canGoForward, webRef: webRef)
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var banner: String {
        let name = DXStore.shared.displayName(account)
        if kind == .mine {
            return "账号：\(name) · 登录态已自动带入：可查看余额、订单统计与个人资料；底部可切换到「任务中心」。网页内用顶部「后退 / 前进」切换页面，点「刷新」重新加载。"
        }
        return "账号：\(name) · 抢到的订单在这里点进详情，按提示「去提交」填写订单编号 / 上传截图，后续操作都在 App 内完成。"
    }
}

private struct H5WebView: UIViewRepresentable {
    let account: Account
    let url: URL
    let reloadToken: Int
    @Binding var canGoBack: Bool
    @Binding var canGoForward: Bool
    let webRef: WebRefHolder

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let contentController = WKUserContentController()
        if !account.userJson.isEmpty,
           let arr = try? JSONSerialization.data(withJSONObject: [account.userJson], options: []),
           let jsArray = String(data: arr, encoding: .utf8) {
            let script = WKUserScript(
                source: "try{localStorage.setItem('tdx-Login', \(jsArray)[0]);}catch(e){}",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
            contentController.addUserScript(script)
        }
        cfg.userContentController = contentController
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        webRef.webView = web
        loadWithCookie(web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        if reloadToken != context.coordinator.lastReload {
            context.coordinator.lastReload = reloadToken
            loadWithCookie(web)
        }
    }

    private func loadWithCookie(_ web: WKWebView) {
        let cookie = HTTPCookie(properties: [
            .domain: "yiyihaowu.cn",
            .path: "/",
            .name: DXConfig.cookieName,
            .value: account.session,
            .secure: "TRUE"
        ])
        let store = WKWebsiteDataStore.default().httpCookieStore
        let req = URLRequest(url: url)
        if let cookie = cookie {
            store.setCookie(cookie) {
                DispatchQueue.main.async { web.load(req) }
            }
        } else {
            web.load(req)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: H5WebView
        var lastReload = 0

        init(parent: H5WebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.canGoBack = webView.canGoBack
            parent.canGoForward = webView.canGoForward
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            parent.canGoBack = webView.canGoBack
            parent.canGoForward = webView.canGoForward
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let u = navigationAction.request.url, u.scheme != "http" && u.scheme != "https" {
                UIApplication.shared.open(u)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
