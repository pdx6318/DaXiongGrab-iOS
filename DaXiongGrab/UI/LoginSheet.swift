import SwiftUI
import WebKit

struct LoginResultData: Equatable {
    var session: String
    var userJson: String = ""
    var phone: String = ""
    var password: String = ""
}

struct LoginSheet: View {
    let accountName: String
    let initialPhone: String
    let initialPassword: String
    let onComplete: (LoginResultData) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0 // 0 = 账号密码登录, 1 = 网页登录 / 手动 Cookie
    @State private var phone = ""
    @State private var password = ""
    @State private var manualCookie = ""
    @State private var busy = false
    @State private var message = ""
    @State private var reloadToken = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if mode == 0 {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("站点登录手机号")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                            TextField("站点登录手机号", text: $phone)
                                .keyboardType(.phonePad)
                                .textFieldStyle(.plain)
                                .dxInput()
                            Text("站点登录密码")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                            SecureField("站点登录密码", text: $password)
                                .textFieldStyle(.plain)
                                .dxInput()
                            Button {
                                Task { await doPasswordLogin() }
                            } label: {
                                HStack {
                                    if busy { ProgressView().tint(.white) }
                                    Text(busy ? "登录中…" : "登录并保存")
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DXPrimaryButton())
                            .disabled(busy)
                            Button("改用网页登录 / 手动 Cookie") {
                                mode = 1
                                message = ""
                            }
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.brand)
                            .frame(maxWidth: .infinity)
                            Text("账号密码仅保存在本机；Cookie 过期或定时前检测到登录失效时会自动重新登录，无需每次输入。也可继续用网页登录 / 手动粘贴 Cookie。")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textHint)
                        }
                        .dxCard()
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("登录成功后会自动捕获 Cookie 并返回；若未自动返回，请点击右上角「完成」")
                                .font(.caption)
                                .foregroundStyle(AppTheme.textHint)
                            WebLoginView(reloadToken: reloadToken) { session, userJson in
                                finish(session: session, userJson: userJson, phone: phone, password: password)
                            }
                            .frame(height: 420)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(AppTheme.inputStroke, lineWidth: 1)
                            }
                            HStack(spacing: 8) {
                                TextField("也可手动粘贴 PHPSESSID", text: $manualCookie)
                                    .textFieldStyle(.plain)
                                    .dxInput()
                                    .autocapitalization(.none)
                                    .disableAutocorrection(true)
                                Button("保存 Cookie") {
                                    let value = DXConfig.extractSessionValue(manualCookie) ?? ""
                                    if value.isEmpty {
                                        message = "Cookie 格式不正确，需要 PHPSESSID 值"
                                    } else {
                                        finish(session: value, userJson: "", phone: phone, password: password)
                                    }
                                }
                                .buttonStyle(DXOutlineButton())
                            }
                            Button("改用账号密码登录") {
                                mode = 0
                                message = ""
                            }
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.brand)
                        }
                        .dxCard()
                    }

                    if !message.isEmpty {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(AppTheme.state("error"))
                    }
                }
                .padding()
            }
            .background(AppTheme.bg)
            .navigationTitle("登录 · \(accountName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if mode == 1 {
                    ToolbarItem(placement: .confirmationAction) {
                        HStack {
                            Button("刷新") { reloadToken += 1 }
                            Button("完成") { captureWebCookie() }
                        }
                    }
                }
            }
        }
        .onAppear {
            phone = initialPhone
            password = initialPassword
        }
    }

    private func doPasswordLogin() async {
        guard phone.trimmingCharacters(in: .whitespaces).range(of: "^1[3456789]\\d{9}$", options: .regularExpression) != nil else {
            message = "请输入正确的 11 位手机号"
            return
        }
        guard !password.isEmpty else {
            message = "请输入密码"
            return
        }
        busy = true
        message = ""
        let res = await DXAPI.login(phone: phone, password: password)
        busy = false
        if !res.ok {
            message = "登录失败：\(res.message)"
            return
        }
        finish(session: res.session, userJson: res.userJson, phone: phone.trimmingCharacters(in: .whitespaces), password: password)
    }

    private func captureWebCookie() {
        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            let values = cookies.filter { $0.domain.contains("yiyihaowu.cn") }
                .map { "PHPSESSID=\($0.value)" }
            let session = DXNetwork.sessionFromCookies(values)
            Task { @MainActor in
                if session.isEmpty {
                    message = "尚未捕获到 Cookie，请先完成登录"
                } else {
                    finish(session: session, userJson: "", phone: phone, password: password)
                }
            }
        }
    }

    private func finish(session: String, userJson: String, phone: String, password: String) {
        onComplete(LoginResultData(session: session, userJson: userJson, phone: phone, password: password))
        dismiss()
    }
}

private struct WebLoginView: UIViewRepresentable {
    let reloadToken: Int
    let onCaptured: (String, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCaptured: onCaptured) }

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: URL(string: DXConfig.loginURL)!))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        if reloadToken > context.coordinator.lastReload {
            context.coordinator.lastReload = reloadToken
            web.load(URLRequest(url: URL(string: DXConfig.loginURL)!))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onCaptured: (String, String) -> Void
        var lastReload = 0

        init(onCaptured: @escaping (String, String) -> Void) {
            self.onCaptured = onCaptured
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                let values = cookies.filter { $0.domain.contains("yiyihaowu.cn") }
                    .map { "PHPSESSID=\($0.value)" }
                let session = DXNetwork.sessionFromCookies(values)
                guard !session.isEmpty else { return }
                webView.evaluateJavaScript("localStorage.getItem('tdx-Login')") { result, _ in
                    let json = result as? String ?? ""
                    Task { @MainActor in self.onCaptured(session, json) }
                }
            }
        }
    }
}
