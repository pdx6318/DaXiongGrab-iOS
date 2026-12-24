import SwiftUI
import WebKit
import Photos

private final class WebRefHolder {
    weak var webView: WKWebView?
}

/// H5 内保存图片 / 下载图片到相册的公共处理（大熊 H5 与石榴 H5 共用）。
/// 需要 Info.plist 中的 NSPhotoLibraryAddUsageDescription（缺失时系统会直接终止 App，即保存到相册闪退）。
enum H5MediaSaver {
    /// 保存下载得到的本地文件：图片写入系统相册，并弹轻提示告知结果
    static func saveDownloadedFile(at url: URL) {
        let data = try? Data(contentsOf: url)
        try? FileManager.default.removeItem(at: url)
        guard let data = data, let image = UIImage(data: data) else {
            showToast("已下载，但内容不是图片，无法保存到相册")
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                showToast("无法保存：请在 设置 > 抢购助手 中允许访问相册")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }, completionHandler: { ok, error in
                if ok {
                    showToast("已保存到相册")
                } else {
                    showToast("保存失败：\(error?.localizedDescription ?? "未知错误")")
                }
            })
        }
    }

    /// 轻提示（自动消失的浮层，不打断当前页面）
    static func showToast(_ text: String) {
        DispatchQueue.main.async {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
                  let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return }
            let tag = 90210
            window.viewWithTag(tag)?.removeFromSuperview()
            let label = UILabel()
            label.tag = tag
            label.text = text
            label.numberOfLines = 0
            label.textAlignment = .center
            label.font = UIFont.systemFont(ofSize: 14, weight: .medium)
            label.textColor = .white
            label.backgroundColor = UIColor.black.withAlphaComponent(0.84)
            label.layer.cornerRadius = 10
            label.layer.masksToBounds = true
            label.alpha = 0
            let maxW = min(window.bounds.width - 60, 300)
            let fit = label.sizeThatFits(CGSize(width: maxW - 32, height: .greatestFiniteMagnitude))
            let w = fit.width + 32
            let h = fit.height + 20
            label.frame = CGRect(x: (window.bounds.width - w) / 2, y: window.bounds.height - 150 - h, width: w, height: h)
            window.addSubview(label)
            UIView.animate(withDuration: 0.2) {
                label.alpha = 1
            } completion: { _ in
                UIView.animate(withDuration: 0.3, delay: 1.6, options: []) {
                    label.alpha = 0
                } completion: { _ in
                    label.removeFromSuperview()
                }
            }
        }
    }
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
        web.uiDelegate = context.coordinator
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

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        var parent: H5WebView
        var lastReload = 0
        private var downloadDestinations: [ObjectIdentifier: URL] = [:]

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
            if let u = navigationAction.request.url {
                let scheme = u.scheme?.lowercased() ?? ""
                // blob: / data: 是网页生成图片（评价图、二维码等）后常见的保存链接，必须放行交给下载处理，
                // 不能走 UIApplication.open（会被系统取消，导致「保存到相册」点了没反应）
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

        // MARK: - WKDownloadDelegate（网页下载链接：图片保存到相册）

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
