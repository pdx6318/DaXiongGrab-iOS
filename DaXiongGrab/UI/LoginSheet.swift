import SwiftUI

/// 大熊账号添加 / 编辑：登录方式与石榴模块一致（手机号密码登录 / 手动 Cookie），并支持编辑显示昵称与备注
struct DXAccountSheet: View {
    let editing: Account?

    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = DXStore.shared
    @State private var mode = 0
    @State private var nickname = ""
    @State private var remark = ""
    @State private var phone = ""
    @State private var password = ""
    @State private var sessionText = ""
    @State private var busy = false
    @State private var message = ""
    @State private var infoMessage = ""
    @State private var didPopulate = false

    private var isEditing: Bool { editing != nil }
    private var trimmedNickname: String { nickname.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedRemark: String { remark.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 编辑已有账号时，手机号 / 密码 / Cookie 是否都没改
    private var credentialsUnchanged: Bool {
        guard let e = editing else { return false }
        let phoneChanged = phone.trimmingCharacters(in: .whitespacesAndNewlines) != e.phone
        let passwordChanged = password != e.password
        let oldSession = DXConfig.extractSessionValue(e.session) ?? e.session
        let newSession = DXConfig.extractSessionValue(sessionText)
            ?? sessionText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !phoneChanged && !passwordChanged && newSession == oldSession
    }

    private var profileChanged: Bool {
        guard let e = editing else { return false }
        let oldNick = e.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldRemark = (e.remark ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedNickname != oldNick || trimmedRemark != oldRemark
    }

    /// 只改了显示昵称 / 备注：可直接本地保存，无需重新登录
    private var canSaveProfileOnly: Bool { isEditing && credentialsUnchanged && profileChanged }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    noteCard
                    profileCard
                    modeCard
                    if mode == 0 { passwordLoginCard } else { manualCard }
                    if canSaveProfileOnly {
                        Button {
                            saveProfileOnly()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                Text("仅保存资料（无需重新登录）")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DXOutlineButton(compact: true))
                        Text("只改了显示昵称 / 备注：直接本地保存，不会重新登录或消耗请求。")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.textHint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !message.isEmpty {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(AppTheme.state("error"))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !infoMessage.isEmpty {
                        Text(infoMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.state("success"))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if isEditing && editing?.hasSession == true {
                        Button {
                            Task { await refreshLoginState() }
                        } label: {
                            HStack {
                                if busy { ProgressView().tint(AppTheme.brand) }
                                Text(busy ? "检测中…" : "用现有 Cookie 校验登录状态并识别昵称")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DXOutlineButton())
                        .disabled(busy)
                    }
                }
                .padding()
            }
            .background(AppTheme.bg)
            .navigationTitle(isEditing ? "编辑大熊账号" : "添加大熊账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { populateIfNeeded() }
        }
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "flame.fill")
                    .foregroundStyle(AppTheme.brand)
                Text("大熊抢购账号")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
            }
            Text("与大熊抢购商品、定时任务绑定保存。推荐用手机号 + 密码登录，Cookie 过期或开抢前检测到失效时会自动重新登录；也可以手动粘贴 PHPSESSID。")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .dxCard()
    }

    private var profileCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("显示昵称（可留空）")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            TextField("例如：站点昵称 / 主号", text: $nickname)
                .textFieldStyle(.plain)
                .dxInput()
            Text("留空时优先显示备注，备注也为空则显示「用户N」。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
            Text("备注（可留空）")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            TextField("例如：主号 / 备用号", text: $remark)
                .textFieldStyle(.plain)
                .dxInput()
        }
        .dxCard()
    }

    private var modeCard: some View {
        Picker("登录方式", selection: $mode) {
            Text("手机号密码登录").tag(0)
            Text("手动 Cookie").tag(1)
        }
        .pickerStyle(.segmented)
        .onChange(of: mode) { _, _ in
            message = ""
            infoMessage = ""
        }
    }

    private var passwordLoginCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("大熊站点登录手机号")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            TextField("手机号", text: $phone)
                .keyboardType(.phonePad)
                .textFieldStyle(.plain)
                .dxInput()
            Text("登录密码")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            SecureField("密码", text: $password)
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
            Text("登录成功后会自动获取 Cookie，并尝试识别站点昵称；密码仅保存在本机，用于登录失效时自动重新登录。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .dxCard()
    }

    private var manualCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("PHPSESSID（抓包获取的会话 Cookie 值，也可粘贴整段 Cookie）")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            TextField("PHPSESSID", text: $sessionText)
                .textFieldStyle(.plain)
                .dxInput()
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                Task { await saveManual() }
            } label: {
                HStack {
                    if busy { ProgressView().tint(.white) }
                    Text(busy ? "校验中…" : "校验并保存")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(DXPrimaryButton())
            .disabled(busy)
            Text("保存时会调用站点接口校验 Cookie，并尽量自动识别昵称；也可以先在上面填写自定义显示昵称。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .dxCard()
    }

    private func populateIfNeeded() {
        guard !didPopulate else { return }
        didPopulate = true
        guard let e = editing else {
            mode = 0
            return
        }
        nickname = e.name
        remark = e.remark ?? ""
        phone = e.phone
        password = e.password
        sessionText = e.session
        mode = e.hasPassword ? 0 : 1
    }

    /// 只修改显示昵称 / 备注时本地保存并关闭，不发起登录或校验请求
    private func saveProfileOnly() {
        guard let e = editing, let idx = store.indexOf(e.id) else { return }
        var acc = store.accounts[idx]
        acc.name = trimmedNickname
        acc.remark = trimmedRemark.isEmpty ? nil : trimmedRemark
        store.updateAccount(acc)
        store.log(store.displayName(acc), "已更新显示昵称 / 备注（仅本地保存，未重新登录）")
        dismiss()
    }

    private func doPasswordLogin() async {
        message = ""
        infoMessage = ""
        if canSaveProfileOnly {
            saveProfileOnly()
            return
        }
        let p = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.range(of: "^1[3456789]\\d{9}$", options: .regularExpression) != nil else {
            message = "请输入正确的 11 位手机号"
            return
        }
        guard !password.isEmpty else {
            message = "请输入密码"
            return
        }
        busy = true
        defer { busy = false }
        let r = await DXAPI.login(phone: p, password: password)
        guard r.ok, !r.session.isEmpty else {
            message = "登录失败：\(r.message.isEmpty ? "请检查手机号 / 密码" : r.message)"
            return
        }
        var auto = r.username
        if auto.isEmpty || DXConfig.isPhoneLike(auto) {
            let d = await DXAPI.fetchDisplayName(r.session)
            if !d.isEmpty { auto = d }
        }
        let nick = isEditing ? trimmedNickname : (trimmedNickname.isEmpty ? auto : trimmedNickname)
        persist(session: r.session, userJson: r.userJson, phoneVal: p, passwordVal: password, nickname: nick)
        dismiss()
    }

    private func saveManual() async {
        message = ""
        infoMessage = ""
        if canSaveProfileOnly {
            saveProfileOnly()
            return
        }
        guard let sess = DXConfig.extractSessionValue(sessionText) else {
            message = "PHPSESSID 格式不正确（需 8–128 位字母数字，或粘贴 PHPSESSID=... / 整段 Cookie）"
            return
        }
        busy = true
        defer { busy = false }
        let state = await DXAPI.checkSession(sess)
        var auto = ""
        if state != .invalid {
            let d = await DXAPI.fetchDisplayName(sess)
            if !d.isEmpty { auto = d }
        }
        let nick = isEditing ? trimmedNickname : (trimmedNickname.isEmpty ? auto : trimmedNickname)
        let note = state == .invalid
            ? "已手动保存 Cookie，但在线校验未通过，请确认 Cookie 是否有效"
            : "Cookie 校验通过，已保存"
        persist(session: sess, userJson: "", phoneVal: phone.trimmingCharacters(in: .whitespacesAndNewlines),
                passwordVal: password, nickname: nick, note: note)
        dismiss()
    }

    private func refreshLoginState() async {
        message = ""
        infoMessage = ""
        guard let e = editing else { return }
        guard let sess = DXConfig.extractSessionValue(sessionText) else {
            message = "当前 Cookie 为空或格式不正确，请重新登录"
            return
        }
        busy = true
        defer { busy = false }
        let state = await DXAPI.checkSession(sess)
        if state == .invalid {
            message = "Cookie 校验失败：登录已失效，请重新登录"
            return
        }
        var name = trimmedNickname
        if name.isEmpty {
            let d = await DXAPI.fetchDisplayName(sess)
            if !d.isEmpty { name = d }
        }
        if var acc = store.account(e.id) {
            acc.session = sess
            if acc.name.isEmpty && !name.isEmpty { acc.name = name }
            store.updateAccount(acc)
            infoMessage = "Cookie 有效" + (name.isEmpty ? "" : " · 昵称 \(name)")
            store.log(store.displayName(acc), "已用现有 Cookie 校验登录状态")
        }
    }

    private func persist(session: String, userJson: String, phoneVal: String, passwordVal: String,
                         nickname: String, note: String? = nil) {
        let cleanNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRemark = trimmedRemark
        let remarkVal: String? = cleanRemark.isEmpty ? nil : cleanRemark
        if let e = editing, let idx = store.indexOf(e.id) {
            var acc = store.accounts[idx]
            acc.name = cleanNick
            acc.remark = remarkVal
            if !session.isEmpty { acc.session = session }
            if !userJson.isEmpty { acc.userJson = userJson }
            if !phoneVal.isEmpty { acc.phone = phoneVal }
            if !passwordVal.isEmpty { acc.password = passwordVal }
            store.updateAccount(acc)
            store.log(store.displayName(acc), note ?? "账号资料已更新并登录")
        } else {
            var acc = Account(productId: DXConfig.defaultProductID)
            acc.name = cleanNick
            acc.remark = remarkVal
            acc.session = session
            acc.userJson = userJson
            acc.phone = phoneVal
            acc.password = passwordVal
            store.accounts.append(acc)
            store.save()
            store.log(store.displayName(acc), note ?? "已添加大熊账号并登录")
        }
        DXScheduler.shared.syncKeepAlive()
    }
}
