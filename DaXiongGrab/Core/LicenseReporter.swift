import Foundation

/// 激活信息上报（只用于后台「卡密管理」展示设备码与到期时间，不参与授权判定）。
/// 免费公共消息通道 ntfy.sh 的固定主题：激活 / 状态变化 / 例行同步时把
/// 卡密ID、设备码、激活时间、到期时间、分钟、状态经 HMAC 签名后 POST 上去；
/// 尽力而为：上报失败静默忽略；同一状态每 6 小时最多重复上报一次。
enum LicenseReporter {
    private static let refreshMs: Int64 = 6 * 3600 * 1000
    private static let retryCooldownMs: Int64 = 10 * 60 * 1000
    private static let lock = NSLock()

    private static var lastSigKey: String { LicenseConfig.reportKey + ".last_sig" }
    private static var lastTryKey: String { LicenseConfig.reportKey + ".last_try" }
    private static var lastOkKey: String { LicenseConfig.reportKey + ".last_ok" }

    /// 上报内容：DXREP1|卡密ID|设备码|激活时间|到期时间|分钟|状态
    static func buildMessage(cardId: String, device: String, activatedAt: Int64, expireAt: Int64,
                             minutes: Int, state: String) -> String {
        "DXREP1|\(cardId)|\(device)|\(activatedAt)|\(expireAt)|\(minutes)|\(state)"
    }

    static func sign(_ message: String) -> String {
        LicenseCrypto.hmacSha256Hex(key: LicenseConfig.reportHmacKey, message: message)
    }

    /// 异步上报当前授权记录（不阻塞调用线程；内容未变且近期已成功 / 刚失败过时跳过）
    /// - Parameters:
    ///   - r: 当前记录
    ///   - state: active / expired / blocked / trial / free
    static func reportAsync(record r: AuthRecord, state: String) {
        let noCard = r.cardId.isEmpty
        // 其余无卡密记录（后台设备直授）不上报，避免把后台已删除的设备记录又带回来
        if noCard && !r.trial && !r.freeAccess { return }
        let msg = buildMessage(cardId: r.cardId, device: r.deviceCode, activatedAt: r.activatedAt,
                               expireAt: r.expireAt, minutes: r.minutes, state: state)
        let sig = sign(msg)
        let now = LicenseServerClock.wallMs()
        DXShared.migrateIfNeeded()
        let ud = DXShared.defaults
        lock.lock()
        let sameSig = sig == (ud.string(forKey: lastSigKey) ?? "")
        let lastOk = Int64(ud.integer(forKey: lastOkKey))
        let lastTry = Int64(ud.integer(forKey: lastTryKey))
        if sameSig {
            if lastOk > 0 && now >= lastOk && now - lastOk < refreshMs {
                lock.unlock()
                return
            }
            if lastTry > 0 && now >= lastTry && now - lastTry < retryCooldownMs {
                lock.unlock()
                return
            }
        }
        ud.set(sig, forKey: lastSigKey)
        ud.set(Int(now), forKey: lastTryKey)
        lock.unlock()

        let topic = LicenseConfig.reportTopic
        let body = Data((msg + "|" + sig).utf8)
        Task.detached(priority: .utility) {
            guard let url = URL(string: "https://ntfy.sh/" + topic) else { return }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.httpMethod = "POST"
            req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.setValue(LicenseConfig.userAgent, forHTTPHeaderField: "User-Agent")
            req.httpBody = body
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    DXShared.defaults.set(Int(LicenseServerClock.wallMs()), forKey: lastOkKey)
                }
            } catch {
                // 尽力而为：上报失败不影响授权与业务功能
            }
        }
    }
}
