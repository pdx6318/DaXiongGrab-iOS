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
        return URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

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
        let localBefore = Int64(Date().timeIntervalSince1970 * 1000.0)
        do {
            let (data, response) = try await shared.data(for: req)
            let localAfter = Int64(Date().timeIntervalSince1970 * 1000.0)
            let http = response as? HTTPURLResponse
            let text = String(data: data, encoding: .utf8)
                ?? String(decoding: data, as: UTF8.self)
            let cookies: [String]
            if let raw = http?.allHeaderFields.first(where: { ($0.key as? String)?.lowercased() == "set-cookie" })?.value {
                if let arr = raw as? [String] { cookies = arr }
                else if let str = raw as? String { cookies = [str] }
                else { cookies = [String(describing: raw)] }
            } else {
                cookies = []
            }
            return DXResponse(
                status: http?.statusCode ?? 0,
                text: text,
                serverDateMs: DXConfig.parseHTTPDate(http?.value(forHTTPHeaderField: "Date")),
                setCookies: cookies,
                localMidMs: (localBefore + localAfter) / 2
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
