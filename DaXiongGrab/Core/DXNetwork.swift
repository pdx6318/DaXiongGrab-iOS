import Foundation

/// 防止 URLSession 自动跟进 3xx（会话失效时 3xx 跳转登录页需被识别为失效）
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct DXResponse {
    let status: Int
    let text: String
    /// 响应头 Date 解析出的服务器 epoch 毫秒
    let serverDateMs: Int64?
    let setCookies: [String]
    /// 请求前后本机时间中点（毫秒），用于估算时钟偏差
    let localMidMs: Int64
    /// 本次请求往返耗时（毫秒）
    let rttMs: Int64
}

enum DXNetError: LocalizedError {
    case transport(String)
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .transport(let s): return s
        case .invalidURL: return "请求地址无效"
        }
    }
}

/// 共享 URLSession 封装：keep-alive 连接池、gzip 自动解压、不自动跟随重定向。
enum DXNetwork {
    static let shared: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 10
        cfg.timeoutIntervalForRequest = DXConfig.readTimeout
        cfg.timeoutIntervalForResource = 30
        cfg.httpCookieStorage = .shared
        cfg.httpCookieAcceptPolicy = .always
        // 会话级关闭自动附带 Cookie：所有业务请求都显式传 Cookie 头，避免多账号串号
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

    /// 登录前清空站点旧 Cookie，避免 HTTPCookieStorage 中残留上一个账号的 PHPSESSID
    static func clearSiteCookies() {
        let storage = HTTPCookieStorage.shared
        for cookie in storage.cookies ?? [] where cookie.domain.contains("yiyihaowu.cn") {
            storage.deleteCookie(cookie)
        }
    }

    static func baseHeaders(cookie: String? = nil, accept: String = DXConfig.acceptJSON) -> [String: String] {
        var h: [String: String] = [
            "Origin": DXConfig.origin,
            "Accept": accept,
            "Referer": DXConfig.referer,
            "User-Agent": DXConfig.userAgent,
            "Accept-Language": DXConfig.acceptLanguage,
            "Connection": "keep-alive"
        ]
        if let cookie = cookie, !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    static func post(url: URL?, body: String = "", headers: [String: String] = [:],
                     contentType: String? = nil, timeout: TimeInterval = DXConfig.readTimeout) async throws -> DXResponse {
        guard let url = url else { throw DXNetError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let contentType = contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        req.httpBody = body.data(using: .utf8) ?? Data()
        return try await send(req)
    }

    static func get(url: URL?, headers: [String: String] = [:],
                    timeout: TimeInterval = DXConfig.readTimeout) async throws -> DXResponse {
        guard let url = url else { throw DXNetError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return try await send(req)
    }

    private static func send(_ req: URLRequest) async throws -> DXResponse {
        // 所有业务请求都显式传 Cookie 头（会话级已关闭自动附带，兼容旧 SDK）
        let localBefore = Int64(Date().timeIntervalSince1970 * 1000.0)
        do {
            let (data, response) = try await shared.data(for: req)
            let localAfter = Int64(Date().timeIntervalSince1970 * 1000.0)
            let http = response as? HTTPURLResponse
            let text = String(data: data, encoding: .utf8)
                ?? String(decoding: data, as: UTF8.self)
            var cookies: [String] = []
            // iOS 的 allHeaderFields 对多个 Set-Cookie 可能只保留一个，需同时读取 HTTPCookieStorage
            for (key, value) in http?.allHeaderFields ?? [:] {
                guard (key as? String)?.lowercased() == "set-cookie" else { continue }
                if let arr = value as? [String] { cookies.append(contentsOf: arr) }
                else { cookies.append(String(describing: value)) }
            }
            if let url = req.url {
                let stored = (HTTPCookieStorage.shared.cookies(for: url) ?? [])
                    .filter { $0.name == DXConfig.cookieName }
                    .map { "\(DXConfig.cookieName)=\($0.value)" }
                cookies.append(contentsOf: stored)
            }
            return DXResponse(
                status: http?.statusCode ?? 0,
                text: text,
                serverDateMs: DXConfig.parseHTTPDate(http?.value(forHTTPHeaderField: "Date")),
                setCookies: cookies,
                localMidMs: (localBefore + localAfter) / 2,
                rttMs: max(0, localAfter - localBefore)
            )
        } catch {
            throw DXNetError.transport("\(type(of: error)): \(error.localizedDescription)")
        }
    }

    /// 从 Set-Cookie 中提取 PHPSESSID 的值
    static func sessionFromCookies(_ values: [String]) -> String {
        for header in values {
            // 多个 Set-Cookie 可能被合并成逗号分隔的一行，逐个分割后再匹配
            for part in header.split(separator: ",") {
                let s = String(part)
                if let match = DXConfig.firstCapture("(?:^|[;\\s])PHPSESSID=([^;\\s,]+)", in: s),
                   let clean = DXConfig.extractSessionValue(match) {
                    return clean
                }
            }
        }
        return ""
    }
}
