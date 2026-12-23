import SwiftUI

/// 石榴账号添加 / 编辑：支持手机号密码登录（自动换取 PHPSESSID 与账号ID），或手动填账号ID + PHPSESSID
struct SLAccountSheet: View {
    let editing: SLAccount?

    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = SLStore.shared
    @State private var mode = 1
    @State private var remark = ""
    @State private var phone = ""
    @State private var password = ""
    @State private var accountIdText = ""
    @State private var sessionText = ""
    @State private var busy = false
    @State private var message = ""
    @State private var infoMessage = ""
    @State private var didPopulate = false

    private var isEditing: Bool { editing != nil }

    private var trimmedRemark: String {
        remark.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 编辑已有账号时，是否只修改了备注（手机号/密码/账号ID/Cookie/登录方式都没变）
    private var remarkOnlyChanged: Bool {
        guard let e = editing else { return false }
        guard trimmedRemark != e.remark.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let sid = e.serverId > 0 ? String(e.serverId) : ""
        return phone == e.phone
            && password == e.password
            && accountIdText.trimmingCharacters(in: .whitespacesAndNewlines) == sid
            && sessionText.trimmingCharacters(in: .whitespacesAndNewlines) == e.session
            && mode == (e.hasPassword ? 0 : 1)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    noteCard
                    remarkCard
                    modeCard
                    if mode == 0 { passwordLoginCard } else { manualCard }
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
                    if isEditing && editing?.isReady == true {
                        Button {
                            Task { await refreshLoginState() }
                        } label: {
                            HStack {
                                if busy { ProgressView().tint(AppTheme.brand) }
                                Text(busy ? "检测中…" : "用现有 Cookie 重新识别账号信息")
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
            .navigationTitle(isEditing ? "编辑石榴账号" : "添加石榴账号")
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
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(AppTheme.brand)
                Text("石榴抢购独立模块")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
            }
            Text("石榴账号、任务与日志独立保存，与大熊抢购互不影响。推荐用手机号 + 密码登录，自动获取会话与账号ID；也可以手动粘贴 PHPSESSID。")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .dxCard()
    }

    private var remarkCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("备注（可留空）")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            TextField("例如：主号 / 备用号", text: $remark)
                .textFieldStyle(.plain)
                .dxInput()
            if remarkOnlyChanged {
                Button {
                    saveRemarkOnly()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("仅保存备注（无需重新登录）")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DXOutlineButton(compact: true))
                Text("只改了备注：直接本地保存，不会重新登录或消耗请求。")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textHint)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            Text("石榴站点登录手机号")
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
            Text("登录成功后会自动拉取账号ID 与昵称；密码仅保存在本机，用于登录失效时自动重新登录。")
                .font(.caption2)
                .foregroundStyle(AppTheme.textHint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .dxCard()
    }

    private var manualCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("账号ID（站点用户ID，纯数字）")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
            TextField("账号ID", text: $accountIdText)
                .keyboardType(.numberPad)
                .textFieldStyle(.plain)
                .dxInput(monospaced: true)
            Text("PHPSESSID（抓包获取的会话 Cookie 值）")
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
                    Text(busy ? "保存中…" : "保存")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(DXPrimaryButton())
            .disabled(busy)
            Text("保存时会用 Cookie 调接口校验并自动识别账号ID / 昵称（需网络可用）。")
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
        remark = e.remark
        phone = e.phone
        password = e.password
        accountIdText = e.serverId > 0 ? String(e.serverId) : ""
        sessionText = e.session
        mode = e.hasPassword ? 0 : 1
    }

    /// 只修改备注时本地保存并关闭，不发起登录/校验请求
    private func saveRemarkOnly() {
        guard let e = editing, let idx = store.indexOf(e.id) else { return }
        var acc = store.accounts[idx]
        acc.remark = trimmedRemark
        store.accounts[idx] = acc
        store.save()
        store.log(store.displayName(acc), "已更新备注（仅本地保存，未重新登录）")
        dismiss()
    }

    private func doPasswordLogin() async {
        message = ""
        infoMessage = ""
        // 仅修改备注：跳过重新登录，直接保存
        if remarkOnlyChanged {
            saveRemarkOnly()
            return
        }
        let p = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !password.isEmpty else {
            message = "请输入手机号和密码"
            return
        }
        busy = true
        defer { busy = false }
        let r = await SLAPI.login(phone: p, password: password)
        guard r.ok else {
            message = r.message.isEmpty ? "登录失败" : r.message
            return
        }
        var name = r.username
        var uid = r.userId
        let info = await SLAPI.fetchUserInfo(session: r.session)
        if info.ok {
            if info.userId > 0 { uid = info.userId }
            if !info.name.isEmpty { name = info.name }
        }
        persist(serverId: uid, session: r.session, nickname: name, phoneVal: p, passwordVal: password)
        dismiss()
    }

    private func saveManual() async {
        message = ""
        infoMessage = ""
        // 仅修改备注：跳过 Cookie 校验，直接本地保存
        if remarkOnlyChanged {
            saveRemarkOnly()
            return
        }
        let sidRaw = accountIdText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid0 = Int64(sidRaw) ?? 0
        guard sid0 > 0 else {
            message = "请填写正确的账号ID（纯数字）"
            return
        }
        guard let sess = SLConfig.validateSession(sessionText) else {
            message = "PHPSESSID 格式不正确（应为 8-128 位字母、数字或 ._~%+-=/）"
            return
        }
        busy = true
        defer { busy = false }
        var sid = sid0
        var name = editing?.nickname ?? ""
        let info = await SLAPI.fetchUserInfo(session: sess)
        if info.ok {
            if info.userId > 0 { sid = info.userId }
            if !info.name.isEmpty { name = info.name }
            persist(serverId: sid, session: sess, nickname: name, phoneVal: phone, passwordVal: password)
            dismiss()
        } else {
            // 校验失败仍允许保存（可能是网络问题），但写入日志提示
            persist(serverId: sid, session: sess, nickname: name, phoneVal: phone, passwordVal: password)
            store.log(store.displayName(id: editing?.id ?? UUID()), "已手动保存 Cookie，但在线校验未通过：\(info.message)")
            dismiss()
        }
    }

    private func refreshLoginState() async {
        message = ""
        infoMessage = ""
        guard let e = editing else { return }
        guard let sess = SLConfig.validateSession(sessionText) else {
            message = "当前 Cookie 为空或格式不正确，请重新登录"
            return
        }
        busy = true
        defer { busy = false }
        let info = await SLAPI.fetchUserInfo(session: sess)
        if info.ok {
            var name = e.nickname
            if !info.name.isEmpty { name = info.name }
            let uid = info.userId > 0 ? info.userId : e.serverId
            accountIdText = String(uid)
            persist(serverId: uid, session: sess, nickname: name,
                    phoneVal: phone, passwordVal: password)
            infoMessage = "Cookie 有效：账号ID \(uid)" + (name.isEmpty ? "" : " · 昵称 \(name)")
        } else {
            message = "Cookie 校验失败：\(info.message)"
        }
    }

    private func persist(serverId: Int64, session: String, nickname: String, phoneVal: String, passwordVal: String) {
        let cleanRemark = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if let e = editing, let idx = store.indexOf(e.id) {
            var acc = store.accounts[idx]
            acc.remark = cleanRemark
            acc.serverId = serverId > 0 ? serverId : acc.serverId
            acc.session = session
            if !cleanNick.isEmpty { acc.nickname = cleanNick }
            if !phoneVal.isEmpty { acc.phone = phoneVal }
            if !passwordVal.isEmpty { acc.password = passwordVal }
            store.accounts[idx] = acc
            store.save()
            store.log(store.displayName(acc), "账号资料已更新（ID \(acc.serverId)）")
        } else {
            var acc = SLAccount()
            acc.remark = cleanRemark
            acc.serverId = serverId
            acc.session = session
            acc.nickname = cleanNick
            acc.phone = phoneVal
            acc.password = passwordVal
            store.addAccount(acc)
            store.log(store.displayName(acc), "已添加石榴账号（ID \(serverId)）")
        }
        DXScheduler.shared.syncKeepAlive()
    }
}
