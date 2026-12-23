import Foundation

/// 经验签的授权清单
struct LicenseManifest {
    let payload: [String: Any]
    let updatedAt: Int64
    var serverOffsetMs: Int64
    let source: String
}

/// 拉取并校验授权清单 auth.json（托管在 GitHub 仓库，多镜像并发拉取，取最先成功且验签通过的一份）。
/// 文件格式：{"p":"<Base64URL(payload JSON)>","s":"<Base64URL(签名)>"}，签名对象为 payload JSON 字符串本身。
enum LicenseAPI {
    private static let maxBodyBytes = 512 * 1024
    /// 并发拉取的总等待上限
    private static let totalWaitMs: Int64 = 7000
    /// 收到第一份实时源后再等一小会儿收集其他实时源结果，取 updatedAt 最新的一份
    private static let liveSettleMs: Int64 = 1800
    /// 只收到 CDN 缓存源时，最多再等这么久看有没有实时源返回
    private static let liveWaitAfterCdnMs: Int64 = 5000

    private struct AttemptResult {
        var manifest: LicenseManifest?
        var http200: Bool = false
    }

    private enum GroupResult {
        case result(AttemptResult)
        case timeout
    }

    /// 并发尝试所有镜像（含自定义地址与上次成功地址）；全部失败抛出面向用户的 LicenseError
    static func fetchManifest() async throws -> LicenseManifest {
        let bases = LicenseConfig.manifestURLs()
        do {
            return try await withThrowingTaskGroup(of: GroupResult.self) { group -> LicenseManifest in
                for base in bases {
                    group.addTask {
                        let r = await fetchOne(base)
                        return .result(r)
                    }
                }
                var anyHttp200 = false
                var completed = 0
                var bestLive: LicenseManifest?
                var bestCdn: LicenseManifest?
                var firstLiveAt: Int64 = 0
                var firstCdnAt: Int64 = 0
                let deadline = LicenseServerClock.wallMs() + totalWaitMs
                while completed < bases.count {
                    let now = LicenseServerClock.wallMs()
                    var waitUntil = deadline
                    if bestLive != nil {
                        waitUntil = min(waitUntil, firstLiveAt + liveSettleMs)
                    } else if bestCdn != nil {
                        waitUntil = min(waitUntil, firstCdnAt + liveWaitAfterCdnMs)
                    }
                    let remain = waitUntil - now
                    if remain <= 0 { break }
                    // 给当前 group 加一个超时哨兵任务：到点仍未全部返回就提前收尾
                    group.addTask {
                        try? await Task.sleep(nanoseconds: UInt64(remain) * 1_000_000)
                        return .timeout
                    }
                    guard let res = try await group.next() else { break }
                    switch res {
                    case .timeout:
                        group.cancelAll()
                        completed = bases.count
                    case .result(let a):
                        completed += 1
                        if let m = a.manifest {
                            if !isCdnMirror(m.source) {
                                if bestLive == nil {
                                    firstLiveAt = LicenseServerClock.wallMs()
                                    bestLive = m
                                } else if m.updatedAt > bestLive!.updatedAt {
                                    bestLive = m
                                }
                            } else {
                                if bestCdn == nil {
                                    firstCdnAt = LicenseServerClock.wallMs()
                                    bestCdn = m
                                } else if m.updatedAt > bestCdn!.updatedAt {
                                    bestCdn = m
                                }
                            }
                        } else if a.http200 {
                            anyHttp200 = true
                        }
                    }
                }
                group.cancelAll()
                if let best = bestLive ?? bestCdn {
                    LicenseConfig.rememberGood(best.source)
                    return best
                }
                if anyHttp200 {
                    throw LicenseError("授权清单校验失败，请稍后重试或联系卖家", offlineOk: false)
                }
                throw LicenseError("无法连接授权服务器，请检查网络后重试", offlineOk: true)
            }
        } catch let e as LicenseError {
            throw e
        } catch {
            throw LicenseError("无法连接授权服务器，请检查网络后重试", offlineOk: true)
        }
    }

    /// 是否为带长缓存的 CDN 镜像（jsDelivr 等）：内容可能滞后数小时，只作兜底
    private static func isCdnMirror(_ url: String) -> Bool {
        let u = url.lowercased()
        return u.contains("jsdelivr.net") || u.contains("statically.io")
    }

    private static func fetchOne(_ base: String) async -> AttemptResult {
        var attempt = AttemptResult()
        let stamp = LicenseServerClock.wallMs()
        let full = base + (base.contains("?") ? "&" : "?") + "_=\(stamp)"
        guard let url = URL(string: full) else { return attempt }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 7)
        req.httpMethod = "GET"
        req.setValue(LicenseConfig.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let t0 = LicenseServerClock.wallMs()
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return attempt }
            attempt.http200 = true
            let dateMs = parseHttpDate(http.value(forHTTPHeaderField: "Date"))
            let t1 = LicenseServerClock.wallMs()
            guard data.count <= maxBodyBytes, let body = String(data: data, encoding: .utf8) else { return attempt }
            var m = try parseManifest(body)
            m = LicenseManifest(payload: m.payload, updatedAt: m.updatedAt, serverOffsetMs: 0, source: base)
            if dateMs > 0 {
                let rtt = max(0, t1 - t0)
                let offset = dateMs + rtt / 2 - t1
                m.serverOffsetMs = abs(offset) <= LicenseConfig.maxClockSkewMs ? offset : 0
            }
            attempt.manifest = m
        } catch {
            // 单个镜像失败忽略，由其他镜像结果决定
        }
        return attempt
    }

    /// 解析并验签清单内容
    static func parseManifest(_ body: String) throws -> LicenseManifest {
        guard let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw LicenseError("授权清单解析失败")
        }
        let p = licenseString(root["p"])
        let s = licenseString(root["s"])
        guard !p.isEmpty, !s.isEmpty else {
            throw LicenseError("授权清单格式错误")
        }
        guard let payloadData = LicenseCrypto.decodeB64Url(p),
              let payloadStr = String(data: payloadData, encoding: .utf8) else {
            throw LicenseError("授权清单解析失败")
        }
        guard LicenseCrypto.verify(message: payloadStr, signatureB64Url: s) else {
            throw LicenseError("授权清单签名无效")
        }
        guard let payload = (try? JSONSerialization.jsonObject(with: Data(payloadStr.utf8))) as? [String: Any] else {
            throw LicenseError("授权清单解析失败")
        }
        guard licenseInt(payload["v"]) == 1 else {
            throw LicenseError("授权清单版本不支持")
        }
        return LicenseManifest(payload: payload, updatedAt: licenseInt64(payload["updatedAt"]), serverOffsetMs: 0, source: "")
    }

    /// 解析 HTTP 响应头 Date（RFC 1123），失败返回 0
    static func parseHttpDate(_ value: String?) -> Int64 {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return 0 }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "GMT")
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let d = fmt.date(from: v) {
            return Int64(d.timeIntervalSince1970 * 1000.0)
        }
        return 0
    }
}
